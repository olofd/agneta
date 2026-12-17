// Media is carried in ordinary ACP content blocks, in order. Never open a path or fetch a URI from a model.
import type { ContentBlock, ImageContent, SessionUpdate, TextContent } from './acp.js';

export const mediaExtension = 'agneta/media';
export interface MediaCapabilities {
  image: boolean;
  audio: boolean;
  video: boolean;
  transcript: boolean;
  videoFrame: boolean;
  imageTypes: string[];
  maxImages: number;
  maxBytes: number;
  /** Whether `agneta/steer` takes the same media as a prompt on this session; absent on an older host (no). */
  steering?: boolean;
}
export type MediaRepresentation =
  | { source: 'audio' | 'video'; representation: 'transcript' }
  | { source: 'video'; representation: 'frame'; atMs: number };
export type MediaDelivery = { index: number } & (
  | MediaRepresentation
  | { source: 'image'; representation: 'image' }
  /** A file link (`resource_link` with a `file:` URI): the engine opens the file itself. */
  | { source: 'file'; representation: 'link' }
);
export interface MediaIssue { index: number; reason: string }
export interface Artwork {
  source: 'agent' | 'tool';
  toolCallId?: string;
  mimeType: string;
  data: string;
  /** Inline raster image for img.src. No engine-supplied URI is used. */
  dataURL: string;
}

const maxBytes = 8 << 20;
function mime(bytes: Uint8Array): string | undefined {
  const head = String.fromCharCode(...bytes.subarray(0, 12));
  if (head.startsWith('\x89PNG\r\n\x1a\n')) return 'image/png';
  if (head.startsWith('\xff\xd8\xff')) return 'image/jpeg';
  if (head.startsWith('GIF87a') || head.startsWith('GIF89a')) return 'image/gif';
  if (head.startsWith('RIFF') && head.slice(8) === 'WEBP') return 'image/webp';
  return undefined;
}

/** A PNG, JPEG, GIF or WebP, detected by signature. Accepts Node Buffers too. */
export function image(bytes: Uint8Array): ImageContent {
  const mimeType = mime(bytes);
  if (!mimeType || bytes.length > maxBytes) throw new RangeError('Expected a PNG, JPEG, GIF or WebP up to 8 MiB.');
  let binary = '';
  for (let i = 0; i < bytes.length; i += 8192) binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
  return { type: 'image', data: btoa(binary), mimeType };
}

/** The app explicitly supplies a transcript. No recording is sent. */
export function transcript(text: string, source: 'audio' | 'video' = 'audio'): TextContent {
  if (!text.trim() || new TextEncoder().encode(text).length > maxBytes) {
    throw new RangeError('Provide nonempty transcript text up to 8 MiB.');
  }
  return { type: 'text', text, _meta: { [mediaExtension]: { source, representation: 'transcript' } } };
}

/** A still selected by the app, at its actual position in the video in milliseconds. */
export function videoFrame(bytes: Uint8Array, atMs: number): ImageContent {
  if (!Number.isSafeInteger(atMs) || atMs < 0) throw new RangeError('Expected nonnegative integer milliseconds.');
  return { ...image(bytes), _meta: { [mediaExtension]: { source: 'video', representation: 'frame', atMs } } };
}

/** Convert an inline block to displayable data. Ignore malformed blocks and unsupported formats. */
export function imageDataURL(block: ContentBlock): string | undefined {
  if (block?.type !== 'image' || typeof block.data !== 'string' || block.data.length > 4 * Math.ceil(maxBytes / 3)) return;
  try {
    const binary = atob(block.data);
    if (binary.length > maxBytes || btoa(binary) !== block.data) return;
    const type = mime(Uint8Array.from(binary.slice(0, 12), c => c.charCodeAt(0)));
    if (type && type === block.mimeType) return 'data:' + type + ';base64,' + block.data;
  } catch { /* malformed base64 */ }
  return undefined;
}

/** Images from an assistant message or a tool's content. Excludes user input, thoughts, links and raw output. */
export function artworkFrom(update: SessionUpdate): Artwork[] {
  const images: Artwork[] = [];
  function add(block: ContentBlock, toolCallId?: string) {
    if (block?.type !== 'image') return;
    const dataURL = imageDataURL(block);
    if (dataURL) images.push({ source: toolCallId === undefined ? 'agent' : 'tool', toolCallId, dataURL,
      mimeType: block.mimeType, data: block.data });
  }
  if (update.sessionUpdate === 'agent_message_chunk') add(update.content);
  if ((update.sessionUpdate === 'tool_call' || update.sessionUpdate === 'tool_call_update') && Array.isArray(update.content)) {
    for (const part of update.content) if (part?.type === 'content') add(part.content, update.toolCallId);
  }
  return images;
}
