/** Longest preview the thread shell carries for its latest visible message. */
export const VISIBLE_MESSAGE_PREVIEW_MAX_CHARS = 200;

/**
 * Collapse whitespace runs to single spaces and cap the length. The shell
 * streams this in place of the message body, so it must stay small and is
 * computed once when the message completes, never per streaming delta.
 */
export function visibleMessagePreview(text: string): string {
  const collapsed = text.replace(/\s+/g, " ").trim();
  return collapsed.length > VISIBLE_MESSAGE_PREVIEW_MAX_CHARS
    ? `${collapsed.slice(0, VISIBLE_MESSAGE_PREVIEW_MAX_CHARS)}…`
    : collapsed;
}
