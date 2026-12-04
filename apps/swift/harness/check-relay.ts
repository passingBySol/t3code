// A local stand-in for the T3 Connect relay (infra/relay), so the Swift relay
// client (T3Net/Relay.swift) runs end to end against the dev server.
//
//   node harness/check-relay.ts          (after swift build -c release --product t3-parity)
//   node harness/check-relay.ts --serve  (keeps the relay up; prints its URL for
//                                         T3_RELAY_URL + T3_CONNECT_CLERK_TOKEN app runs)
//
// It decodes every request with the relay's contract schemas and verifies DPoP
// proofs with the shared verifier. Where the real relay asks the environment to
// mint a thumbprint-bound credential, this one takes a pairing credential from the
// dev server's admin API, which the environment then binds at `/oauth/token`.
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodeHttp from "node:http";
import { Schema } from "effect";
import {
  RelayDpopAccessTokenResponse,
  RelayEnvironmentConnectRequest,
  RelayEnvironmentConnectResponse,
  RelayEnvironmentStatusResponse,
  RelayListEnvironmentsResponse,
} from "@t3tools/contracts/relay";
import { verifyDpopProof } from "@t3tools/shared/dpop";

const CLERK_TOKEN = "fake-clerk-session-jwt";
const [port] = NodeFS.readFileSync("/tmp/t3seed/ports", "utf8").trim().split(/\s+/);
const server = process.env.T3_SERVER ?? `http://127.0.0.1:${port}`;
const adminBearer =
  process.env.T3_BEARER ?? NodeFS.readFileSync("/tmp/t3seed/bearer", "utf8").trim();
const descriptor = (await (await fetch(`${server}/.well-known/t3/environment`)).json()) as {
  environmentId: string;
  label: string;
};
const endpoint = {
  httpBaseUrl: server,
  wsBaseUrl: server.replace(/^http/, "ws"),
  providerKind: "t3_relay" as const,
};

const stats = { mints: 0, connects: 0, status: 0, rejected: 0, failures: [] as string[] };
const tokens = new Map<string, { jkt: string; expiresAt: number; scope: string }>();
let rejectNext = false;

const httpServer = NodeHttp.createServer(async (request, response) => {
  const chunks: Buffer[] = [];
  for await (const chunk of request) chunks.push(chunk as Buffer);
  const body = Buffer.concat(chunks).toString();
  const url = new URL(request.url ?? "/", relayUrl);
  const reply = (status: number, value: unknown) => {
    if (status >= 400)
      stats.failures.push(`${request.method} ${url.pathname} ${status} ${JSON.stringify(value)}`);
    response.writeHead(status, { "content-type": "application/json" });
    response.end(JSON.stringify(value));
  };
  const proof = (accessToken?: string) =>
    verifyDpopProof({
      proof: String(request.headers.dpop ?? ""),
      method: request.method ?? "GET",
      url: `${relayUrl}${url.pathname}`,
      nowEpochSeconds: Math.floor(Date.now() / 1000),
      ...(accessToken ? { expectedAccessToken: accessToken } : {}),
    });
  // Bearer DPoP calls: the token must be live, bound to the proof's key, and carry the scope.
  const dpopPrincipal = (scope: string) => {
    const [kind, token] = String(request.headers.authorization ?? "").split(" ");
    const record = token ? tokens.get(token) : undefined;
    if (kind !== "DPoP" || !record || record.expiresAt < Date.now() || rejectNext) {
      if (rejectNext) stats.rejected += 1;
      rejectNext = false;
      reply(401, {
        _tag: "RelayAuthInvalidError",
        code: "auth_invalid",
        reason: "invalid_bearer",
        traceId: "fake",
      });
      return null;
    }
    const verified = proof(token);
    if (
      !verified.ok ||
      verified.thumbprint !== record.jkt ||
      !record.scope.split(" ").includes(scope)
    ) {
      reply(401, {
        _tag: "RelayAuthInvalidError",
        code: "auth_invalid",
        reason: "invalid_dpop",
        traceId: "fake",
      });
      return null;
    }
    return record;
  };

  try {
    if (request.method === "POST" && url.pathname === "/control/reject-next") {
      rejectNext = true;
      return reply(200, {});
    }
    if (request.method === "GET" && url.pathname === "/control/stats") return reply(200, stats);
    if (request.method === "GET" && url.pathname === "/v1/environments") {
      if (request.headers.authorization !== `Bearer ${CLERK_TOKEN}`)
        return reply(401, { reason: "invalid_bearer" });
      const listed = {
        environments: [
          {
            environmentId: descriptor.environmentId,
            label: descriptor.label,
            endpoint,
            linkedAt: new Date().toISOString(),
          },
        ],
      };
      Schema.decodeUnknownSync(RelayListEnvironmentsResponse)(listed);
      return reply(200, listed);
    }
    if (request.method === "POST" && url.pathname === "/v1/client/dpop-token") {
      const form = Object.fromEntries(new URLSearchParams(body));
      const verified = proof();
      if (
        form.grant_type !== "urn:ietf:params:oauth:grant-type:token-exchange" ||
        form.subject_token_type !== "urn:ietf:params:oauth:token-type:jwt" ||
        form.requested_token_type !== "urn:ietf:params:oauth:token-type:access_token" ||
        form.client_id !== "t3-web" ||
        form.resource !== relayUrl ||
        form.subject_token !== CLERK_TOKEN ||
        !verified.ok ||
        "ath" in
          JSON.parse(
            Buffer.from(String(request.headers.dpop).split(".")[1]!, "base64url").toString(),
          )
      ) {
        return reply(401, {
          _tag: "RelayAuthInvalidError",
          reason: "invalid_bearer",
          form,
          verified,
        });
      }
      const scopes = form.scope!.split(" ");
      if (
        !scopes.every((scope) => scope === "environment:connect" || scope === "environment:status")
      ) {
        return reply(401, { reason: "scope", scope: form.scope });
      }
      stats.mints += 1;
      const token = `relay-token-${stats.mints}`;
      const expiresIn = Number(process.env.FAKE_RELAY_TTL ?? 1800);
      tokens.set(token, {
        jkt: verified.thumbprint,
        expiresAt: Date.now() + expiresIn * 1000,
        scope: form.scope!,
      });
      const issued = {
        access_token: token,
        issued_token_type: "urn:ietf:params:oauth:token-type:access_token",
        token_type: "DPoP",
        expires_in: expiresIn,
        scope: form.scope,
      };
      Schema.decodeUnknownSync(RelayDpopAccessTokenResponse)(issued);
      return reply(200, issued);
    }
    const match = url.pathname.match(/^\/v1\/environments\/([^/]+)\/(status|connect)$/);
    if (request.method === "POST" && match) {
      const [, environmentId, action] = match;
      const record = dpopPrincipal(
        action === "status" ? "environment:status" : "environment:connect",
      );
      if (!record) return;
      if (environmentId !== descriptor.environmentId) return reply(404, { reason: "not_found" });
      if (action === "status") {
        stats.status += 1;
        const status = {
          environmentId,
          endpoint,
          status: "online",
          checkedAt: new Date().toISOString(),
        };
        Schema.decodeUnknownSync(RelayEnvironmentStatusResponse)(status);
        return reply(200, status);
      }
      const input = Schema.decodeUnknownSync(RelayEnvironmentConnectRequest)(JSON.parse(body));
      if ((input.clientProofKeyThumbprint ?? input.clientKeyThumbprint) !== record.jkt) {
        return reply(401, { reason: "thumbprint" });
      }
      const minted = await fetch(`${server}/api/auth/pairing-token`, {
        method: "POST",
        headers: { authorization: `Bearer ${adminBearer}`, "content-type": "application/json" },
        body: JSON.stringify({ label: "fake relay connect" }),
      });
      if (!minted.ok) return reply(502, { reason: "mint", status: minted.status });
      const { credential } = (await minted.json()) as { credential: string };
      stats.connects += 1;
      const connected = {
        environmentId,
        endpoint,
        credential,
        expiresAt: new Date(Date.now() + 120_000).toISOString(),
      };
      Schema.decodeUnknownSync(RelayEnvironmentConnectResponse)(connected);
      return reply(200, connected);
    }
    reply(404, { reason: "route" });
  } catch (error) {
    reply(400, { reason: String(error) });
  }
});

await new Promise<void>((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
const relayUrl = `http://127.0.0.1:${(httpServer.address() as { port: number }).port}`;

if (process.argv.includes("--serve")) {
  console.log(
    `relay ${relayUrl} clerk-token ${CLERK_TOKEN} environment ${descriptor.environmentId}`,
  );
} else {
  const binary = new URL("../.build/release/t3-parity", import.meta.url).pathname;
  let failed = false;
  try {
    const output = await new Promise<string>((resolve, reject) =>
      NodeChildProcess.execFile(
        binary,
        ["relay-live", relayUrl, CLERK_TOKEN, descriptor.environmentId],
        (error, stdout) => (error ? reject(Object.assign(error, { stdout })) : resolve(stdout)),
      ),
    );
    console.log(output.trimEnd());
  } catch (error) {
    console.log(String((error as { stdout?: string }).stdout ?? error));
    failed = true;
  }
  // Expected failures are the rejected-token retry and the unknown environment.
  console.log(`relay stats: ${JSON.stringify({ ...stats, failures: stats.failures.length })}`);
  httpServer.close();
  process.exit(failed ? 1 : 0);
}
