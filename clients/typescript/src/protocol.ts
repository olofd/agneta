// Agneta's side of the app protocol (docs/APP_PROTOCOL.md): every method an app may call, every notification and
// request Agneta sends, and the shapes they carry. Field names are the wire's, so these types also read raw messages.
import type {
  ContentBlock, Implementation, McpServerHttp, Meta, RequestPermissionRequest, RequestPermissionResponse,
  SessionConfigOption, SessionModeState, SessionNotification, StopReason, Usage
} from './acp.js';

/** The kinds of provider: a Claude or ChatGPT plan, or an Anthropic or OpenAI API key. */
export type ProviderKind = 'claude' | 'chatgpt' | 'anthropic-key' | 'openai-key';
export const providerKinds: readonly ProviderKind[] = ['claude', 'chatgpt', 'anthropic-key', 'openai-key'];

/** The engines Agneta runs today. Another may be added: the type stays open. */
export type EngineId = 'claude-code' | 'codex' | 'goose' | 'opencode' | (string & {});

/** How far a task reaches (docs/APP_PROTOCOL.md, Sandbox). */
export type SandboxLevel = 'contained' | 'developer';

/** The built-in tools a session may use, least first. */
export type ToolsLevel = 'app-only' | 'read' | 'workspace';

export type EngineState = 'ready' | 'downloading' | 'downloadable' | 'failed' | 'unavailable';

// MARK: Before pairing

export interface CatalogEngineOffer {
  id: EngineId;
  /** The modes this engine can provide on this kind of provider. */
  sandboxLevels: SandboxLevel[];
  /** Present (true) where Agneta's policy can't confine the engine's own tools on this kind. */
  uncontained?: boolean;
}

export interface CatalogProvider {
  kind: ProviderKind;
  name: string;
  /** Whether one of this kind is connected in Agneta. */
  connected: boolean;
  engines: CatalogEngineOffer[];
}

export interface CatalogEngine {
  id: EngineId;
  name: string;
  state: EngineState;
  reason?: string;
}

/** `agneta/catalog`: what this Agneta offers any app. It never names the user's accounts. */
export interface Catalog {
  providers: CatalogProvider[];
  engines: CatalogEngine[];
  /** Whether any provider is connected. */
  connected: boolean;
  /**
   * Agneta's version, as its bundle says: `0.10.0-dev` for a development build of 0.10 (`0.0.0` before), `dev` with no bundle (the headless host,
   * `swift run`). Absent from Agnetas before it was added.
   */
  version?: string;
}

export interface SetupParams {
  /** The app's name, shown in Agneta's window. */
  name?: string;
  /** Narrows the window to one kind of provider. */
  kind?: ProviderKind;
}

// MARK: Pairing

/** What the app will need, shown to the user in Agneta's approval window. Ask for no more than the app's features need. */
export interface PairingScope {
  /** The most built-in tools its sessions will use. Default: `app-only`. */
  tools?: ToolsLevel;
  /** The user's folders its sessions will work in: absolute paths. */
  folders?: string[];
  /** The provider kinds wanted, or `"all"`. Left out, the user picks among all providers. */
  providers?: 'all' | ProviderKind[];
  /** The engines wanted, or `"all"`. Left out, every engine. */
  engines?: 'all' | EngineId[];
  /** The mode wanted. `"any"` is the same as leaving it out. Applies only with `workspace` tools. */
  sandbox?: SandboxLevel | 'any';
}

export interface PairParams {
  name: string;
  scope?: PairingScope;
}

/** Something the scope asked for and didn't get, and why. */
export interface UnmetItem {
  provider?: ProviderKind;
  engine?: EngineId;
  sandbox?: SandboxLevel;
  reason: string;
}

/** `agneta/requestAccess`: more than the app has, in the same terms as pairing's scope. */
export interface RequestAccessParams {
  scope: PairingScope;
}
/** What the app may use after asking for more, and what of the ask it didn't get. */
export interface RequestAccessResult {
  /** False when the grant already gave everything asked: no window was shown. */
  changed: boolean;
  access: Access;
  unmet: UnmetItem[];
}

export interface PairResult {
  /** Send it in `initialize`. Keep it only when `remembered`. */
  token: string;
  /** Always Allow (true) or Allow Once (false: the token ends with this connection). */
  remembered: boolean;
  access: Access;
  /** What of the scope wasn't given. Empty when everything was. */
  unmet: UnmetItem[];
}

export interface PairingCodeParams {
  /** Six digits, also shown in Agneta's approval window. */
  code: string;
  name: string;
}

/**
 * The user is busy with the app's waiting `agneta/pair` or `agneta/requestAccess` (connecting a provider from the
 * approval window): the request waits up to `seconds` more from now. The client extends its timeout to match.
 */
export interface PairingWaitParams {
  seconds: number;
}

// MARK: Access

/** What a session on an engine can do beyond plain ACP. */
export interface SessionCapabilities {
  media?: import('./media.js').MediaCapabilities;
  engine: EngineId;
  /** `agneta/steer` works. */
  steer: boolean;
  /** `agneta/fork` works. */
  fork: boolean;
  /** `agneta/instructions/set` works. */
  instructionsBetweenTurns: boolean;
  /** Per-call cost is known while the turn runs, so `maxCostUSD` can be enforced. */
  reportsCost: boolean;
}

/** A provider (an account) the app may use. */
export interface AccessProvider {
  /** The account id: `_meta.agneta.account` in `session/new`. */
  id: string;
  label: string;
  kind: ProviderKind;
  /** Paused by the user: nothing new starts on it. */
  paused: boolean;
  /** Waits for the user to sign in again in Agneta. */
  needsSignIn: boolean;
  /** The engines its tasks may run on now or after a download, the default first. */
  engines: EngineId[];
  defaultEngine?: EngineId | null;
  /** Engines here whose own tools Agneta's policy doesn't confine: they provide developer access only. */
  uncontained: EngineId[];
  /** For each engine, the modes it can provide here. */
  sandboxLevels: Record<string, SandboxLevel[]>;
  /** Engines the app may use here that can't run while its spending limit counts this provider: they report no cost (Codex on an OpenAI key). */
  uncounted?: EngineId[];
}

interface AccessEngineBase {
  id: EngineId;
  name: string;
}

/** An engine the app may use, as it is on this Mac, discriminated by `state`. */
export type AccessEngine =
  | (AccessEngineBase & { state: 'ready'; capabilities?: SessionCapabilities })
  | (AccessEngineBase & { state: 'downloading'; received?: number; total?: number })
  | (AccessEngineBase & { state: 'downloadable'; size?: number })
  | (AccessEngineBase & { state: 'failed'; reason?: string })
  | (AccessEngineBase & { state: 'unavailable'; reason?: string });

export interface AccessScope {
  tools: ToolsLevel;
  folders: string[];
  /** The most the app's tasks may do, as the user chose. */
  sandbox: SandboxLevel;
}

/** What the app may use: the same object from `initialize`, pairing, `agneta/access` and `agneta/accessChanged`. */
export interface Access {
  providers: AccessProvider[];
  engines: AccessEngine[];
  /** `"all"` (including engines added later) or the ids the user ticked. */
  allowedEngines: 'all' | EngineId[];
  scope: AccessScope;
  /** The app's own workspace, made by Agneta. */
  workspace?: string;
  /** The limits the user set for the app in Agneta, and where it stands; absent when there are none. */
  limits?: AppLimits;
}

/** The limits the user set for the app (APP_PROTOCOL.md, Limits the user sets). Each is absent when not set. */
export interface AppLimits {
  /** Spending on API keys (never a plan's), at the engines' prices. */
  spend?: {
    max: number;
    currency: 'USD';
    period: 'day' | 'week' | 'month';
    whenReached: 'stop' | (string & {});
    /** Spent in this period, running turns included. */
    used: number;
    resetsAt?: string;
    /** It counts tasks on accounts with this billing. */
    billing: 'api-key';
    /** The engines it counts, by when their cost is known. */
    counted: Record<string, 'live' | 'turn-end'>;
    /** Engines it can't count, which the app's tasks on API keys can't use while it's set. */
    uncounted: EngineId[];
  };
  /** Turns running at once; more wait (`agneta/queued` with `waitingFor: "app"`). */
  atOnce?: { max: number; running: number };
  /** New tasks (`session/new`, `agneta/fork`) in a rolling hour or a day. */
  newTasks?: { max: number; period: 'hour' | 'day'; whenReached: 'stop' | (string & {}); used: number; resetsAt?: string };
}

// MARK: initialize

export interface InitializeParams {
  protocolVersion: number;
  clientCapabilities: Record<string, unknown>;
  clientInfo?: Implementation;
  _meta: { agneta: { token: string }; [key: string]: unknown };
}

/** Agneta's extensions, listed in `initialize`. */
export type AgnetaExtension =
  | 'agneta/policy' | 'agneta/leave' | 'agneta/access' | 'agneta/catalog' | 'agneta/setup' | 'agneta/task' | 'agneta/instructions'
  | 'agneta/steer' | 'agneta/stop' | 'agneta/usage' | 'agneta/limit' | 'agneta/queue' | 'agneta/fork' | 'agneta/rateLimited' | 'agneta/steerRead' | 'agneta/trace'
  | 'agneta/appLimits' | 'agneta/appTools' | 'agneta/result' | 'agneta/requestAccess'
  | (string & {});

export interface InitializeResult {
  protocolVersion: number;
  agentCapabilities: {
    loadSession?: boolean;
    promptCapabilities?: { image?: boolean; audio?: boolean; embeddedContext?: boolean };
    mcpCapabilities?: { http?: boolean; sse?: boolean };
    sessionCapabilities?: Record<string, unknown>;
    [key: string]: unknown;
  };
  authMethods?: unknown[];
  agentInfo?: Implementation;
  _meta: {
    agneta: {
      extensions: AgnetaExtension[];
      access: Access;
      /** What structured results can do in this Agneta; absent from Agnetas before it was added. */
      results?: ResultCapabilities;
    };
    [key: string]: unknown;
  };
}

// MARK: Sessions

/** The session policy, `_meta["agneta/policy"]` (docs/APP_PROTOCOL.md, agneta/policy). Anything Agneta can't enforce is refused. */
export interface Policy {
  /** Default `workspace` (no more than the grant's). */
  tools?: ToolsLevel;
  /** `none` (the default) for contained sessions. A list of hosts isn't supported yet; `{allow: []}` means `none`. */
  network?: 'none' | { allow: string[] };
  /** What this session should get, no more than the grant's. Without it: the grant's for `workspace` tools, else contained. */
  sandbox?: SandboxLevel;
  /** `ask-app` (the default): permission requests reach the app. `never-ask`: the policy is the permission. */
  approval?: 'ask-app' | 'never-ask';
  readable?: string[];
  writable?: string[];
  /** Read-only even inside the workspace. */
  readOnly?: string[];
  /** Neither readable nor writable, even inside allowed folders. */
  denied?: string[];
  /**
   * Paths neither readable nor writable by sandbox regular expression, made later ones included (an app's documents by
   * their extension). The session's folders, build caches and required engine paths keep their usual sandbox
   * permissions. Offered when `initialize` lists
   * `policy.deniedPatterns`.
   */
  deniedPatterns?: string[];
  /** Variables for shell commands (some names are refused: see the protocol). */
  toolEnvironment?: Record<string, string>;
  /** Loopback ports shell commands may reach. In a contained session, only ports your app serves itself (start them first). */
  toolPorts?: number[];
  /** Unix sockets shell commands may reach. In a contained session, only those in granted folders or your app serves itself. */
  toolSockets?: string[];
  limits?: PolicyLimits;
  /**
   * The groups of the engine's own tools the session keeps, the same names on every engine. Only narrows: what `tools`,
   * `sandbox` and `network` don't give stays out. Without it, everything they give. An engine that can't honour it is
   * refused with `UnenforceableError` (`fields: ['builtins']`).
   */
  builtins?: BuiltinGroup[];
}

/**
 * A group of an engine's own tools (`builtins` in the policy): reading, editing, shell commands, the web, the engine's
 * own subagents, skills, and tools that run nothing (to-do lists, plans, questions).
 */
export type BuiltinGroup = 'read' | 'edit' | 'execute' | 'web' | 'subagents' | 'skills' | 'planning';

export interface PolicyLimits {
  /** Model calls within one prompt (default 200). */
  maxTurns?: number;
  /** A prompt's wall time (default 4 hours). */
  maxSeconds?: number;
  /** The task's known cost so far, across resumes. Only on engines that report cost while a turn runs. */
  maxCostUSD?: number;
  /** The model's output within one prompt, in tokens, over all its calls; past it the turn stops as `max_tokens`. */
  maxOutputTokens?: number;
}

/** `_meta["agneta/task"]`: shown in Agneta's menu. */
export interface TaskInfo {
  title?: string;
  /** What the user is told before pressing Stop, such as "Example App keeps the work so far". */
  stopWarning?: string;
}

/**
 * How the engine offers the app's MCP tools (`_meta["agneta/appTools"]`). `always`: every tool, with its description and
 * schema, in the model's context from the first request, on every engine (Claude Code otherwise defers them behind its
 * tool search). `engine` (the default): each engine's own behaviour.
 */
export type AppToolsLoad = 'always' | 'engine';

/** `_meta["agneta/trace"]`: live trace delivery. */
export interface TraceDelivery {
  live: boolean;
  /** `["acp"]` adds the raw JSON-RPC frames of both connections. */
  include?: TraceRecordType[];
}

/** The `_meta` of `session/new`, `session/load` and `agneta/fork`. */
export interface SessionRequestMeta {
  agneta?: { account?: string; engine?: EngineId; [key: string]: unknown };
  'agneta/policy'?: Policy;
  'agneta/task'?: TaskInfo;
  'agneta/instructions'?: { text: string };
  'agneta/appTools'?: { load: AppToolsLoad };
  'agneta/trace'?: TraceDelivery;
  'agneta/result'?: ResultDeclaration;
  [key: string]: unknown;
}

export interface NewSessionParams {
  /** Absolute; the session's workspace. */
  cwd: string;
  mcpServers: McpServerHttp[];
  /** ACP's instructions field; `_meta["agneta/instructions"]` is Agneta's. */
  systemPrompt?: { content: ContentBlock[] } | unknown;
  _meta?: SessionRequestMeta;
  [key: string]: unknown;
}

export interface LoadSessionParams {
  sessionId: string;
  cwd: string;
  /** Pass the tool servers again: their bearers are per session. */
  mcpServers: McpServerHttp[];
  _meta?: SessionRequestMeta;
  [key: string]: unknown;
}

export interface ForkParams {
  /** The task to copy, open or finished. */
  sessionId: string;
  mcpServers: McpServerHttp[];
  cwd?: string;
  _meta?: SessionRequestMeta;
  [key: string]: unknown;
}

/** What Agneta adds to the reply of `session/new`, `session/load` and `agneta/fork`. */
export interface SessionResultAgneta {
  account: string;
  /** Whether the session has an engine process of its own. */
  dedicatedEngine: boolean;
  capabilities: SessionCapabilities;
  /** The mode the task really got. */
  sandbox: SandboxLevel;
  /** The `agneta/appTools` it runs with, and whether the app's tools are in the model's first request (null: not known). */
  appTools?: { load: AppToolsLoad; upfront: boolean | null };
  /** The groups of the engine's own tools the session has, with the policy's `builtins` applied (null: not known). */
  builtins?: BuiltinGroup[] | null;
  /** `session/load`: true. */
  resumed?: boolean;
  /** `agneta/fork`: the source task. */
  forkOf?: string;
  /** For a session that declared structured results: what its prompts may ask for. */
  results?: SessionResults;
  [key: string]: unknown;
}

export interface SessionResult {
  /** Agneta's id (a load's reply has none: it's the id loaded). */
  sessionId?: string;
  configOptions?: SessionConfigOption[] | null;
  modes?: SessionModeState | null;
  _meta: { agneta: SessionResultAgneta; [key: string]: unknown };
  [key: string]: unknown;
}

// MARK: Turns

export interface PromptParams {
  sessionId: string;
  prompt: ContentBlock[];
  _meta?: Meta;
}

/** A turn's usage from the engine's own records (docs/APP_PROTOCOL.md, Turns). Unknown values are null, never guessed. */
export interface AgnetaUsage {
  modelCalls: number | null;
  models: string[];
  inputTokens: number | null;
  outputTokens: number | null;
  cacheReadTokens: number | null;
  cacheWriteTokens: number | null;
  cost: number | null;
  /** `estimated` for API keys; `plan-equivalent` for subscriptions, where nothing is charged per call. */
  costKind: 'estimated' | 'plan-equivalent' | null;
  /** The task's known cost so far, across resumes. */
  taskCost: number | null;
  billing: 'api-key' | 'subscription' | 'unknown' | (string & {});
  account: string;
  ms: number | null;
  msToFirstToken: number | null;
  /** `engine-ledger` (per-call records) or `engine-turn-totals` (the engine's own totals). */
  basis: 'engine-ledger' | 'engine-turn-totals' | (string & {});
  /** Where the app stands against the spending limit the user set for it, when there is one. */
  app?: { spent: number; max: number; period: 'day' | 'week' | 'month'; resetsAt: string | null; unpriced?: boolean };
}

/** Which limit stopped a turn: the app's policy's, or the spending limit the user set for the app (`appSpend`). */
export interface LimitHit {
  limit: 'maxTurns' | 'maxSeconds' | 'maxCostUSD' | 'maxOutputTokens' | 'appSpend';
  value: number;
  /** `app` for the policy's limits, `user` for the limit the user set in Agneta. */
  setBy?: 'app' | 'user';
  /** For `appSpend`: its period and when it resets. */
  period?: 'day' | 'week' | 'month';
  resetsAt?: string | null;
  /** The engine didn't stop in time, so Agneta ended the session: load it again to go on. */
  sessionEnded?: boolean;
}

export interface PromptResult {
  sessionId?: string;
  stopReason: StopReason;
  usage?: Usage;
  _meta?: { 'agneta/media'?: import('./media.js').MediaDelivery[]; 'agneta/usage'?: AgnetaUsage; 'agneta/limit'?: LimitHit; 'agneta/result'?: StructuredResult; [key: string]: unknown };
  [key: string]: unknown;
}

// MARK: Structured results (docs/APP_PROTOCOL.md, Structured results)

/** A JSON Schema, as plain data (Agneta takes the 2020-12 subset its protocol lists, and refuses anything else). */
export type JsonSchema = { readonly [key: string]: unknown };

/**
 * `_meta["agneta/result"]` on `session/new`, `session/load` and `agneta/fork`: the schemas this session's prompts may
 * ask for, by name, and the one every prompt asks for unless it opts out (`every`). `{ schema }` is the shorthand for one
 * schema named `result`, asked for on every prompt. Each root must be `"type": "object"`. A load or fork without it
 * keeps the original's.
 */
export type ResultDeclaration =
  | { schemas: { [name: string]: JsonSchema }; every?: string }
  | { schema: JsonSchema };

/**
 * `_meta["agneta/result"]` on `session/prompt`: a declared schema by name (without one, the session's `every`), with the
 * calls of the result tools the model gets this turn (1 to 10, default 3); or `false`, no result this turn in a session
 * with `every`.
 */
export type ResultAsk = { name?: string; attempts?: number } | false;

/** How the model returned the result: through the result tool Agneta serves (version 1's only mechanism). */
export type ResultMechanism = 'tool' | (string & {});

/**
 * `_meta.agneta.results` in `initialize`: the mechanisms Agneta can return a value through (version 1: the result tool),
 * and whether it can ask the model again for a missing value (`followUps`) or take a schema in a prompt (`adHoc`).
 */
export interface ResultCapabilities {
  mechanisms: ResultMechanism[];
  followUps: boolean;
  adHoc: boolean;
}

/** What a session that declared results can ask for: `_meta.agneta.results` in the reply that opened it. */
export interface SessionResults {
  /** The declared schemas' names. */
  declared: string[];
  /** The one every prompt asks for, or null. */
  every: string | null;
  mechanism: ResultMechanism;
  /** The declared schemas by name, as Agneta recorded them (as sent); absent from Agnetas before it was added. */
  schemas?: { [name: string]: JsonSchema };
}

/** One way a value failed its schema. */
export interface ResultIssue {
  /** A JSON Pointer into the value (`/total`, `` for the whole). */
  path: string;
  /** The schema keyword it broke (`type`, `required`, …). */
  keyword: string;
  message: string;
  /** A JSON Pointer into the schema, to the keyword. */
  schemaPath: string;
}

/**
 * Why a turn has no value: `stopped` (cancelled, the user's Stop, a limit, or cancelled while it waited in the queue),
 * `refused` (the model refused), `truncated` (it ran out of output tokens), `not-submitted` (it ended without calling the
 * result tool the turn asks for).
 */
export type ResultMissingReason = 'stopped' | 'refused' | 'truncated' | 'not-submitted' | (string & {});

interface StructuredResultBase {
  /** The schema asked for. */
  name: string;
  mechanism: ResultMechanism;
  /**
   * The calls of the session's result tools that reached Agneta in the turn, valid or not, another result's tool
   * included (a call the engine refused itself never reaches Agneta).
   */
  attempts: number;
}

/** A value that was refused, as the report carries it: the value, or why it's left out, and what was wrong. */
interface RefusedValue {
  /** The last refused value; absent when `valueOmitted`. */
  value?: unknown;
  /** Why the value is left out (it nested too deeply to carry back). */
  valueOmitted?: string;
  /** At most 20. */
  issues: ResultIssue[];
}

/**
 * A turn's structured result, `_meta["agneta/result"]` on the prompt's reply (or, when the engine failed after a value
 * was accepted, on the error's data), discriminated by `status`. A missing or invalid result is still a successful
 * reply: the turn ran.
 */
export type StructuredResult =
  /** `value` matches the schema. The first valid value is final. */
  | (StructuredResultBase & { status: 'valid'; value: unknown })
  /** Only values that didn't match, and the turn ended or its attempts ran out. */
  | (StructuredResultBase & RefusedValue & { status: 'invalid' })
  /** No value, for `reason`; with the last refused value and its issues when one was refused before the turn ended. */
  | (StructuredResultBase & Partial<RefusedValue> & { status: 'missing'; reason: ResultMissingReason });

/** The structured result in a reply's `_meta` or an error's `data` (`value["agneta/result"]`), or null when there's none. */
export function structuredResult(carrier: unknown): StructuredResult | null {
  const report = carrier && typeof carrier === 'object' ? (carrier as Record<string, unknown>)['agneta/result'] : undefined;
  if (!report || typeof report !== 'object') return null;
  const fields = report as Record<string, unknown>;
  if (typeof fields.status !== 'string' || typeof fields.name !== 'string' || typeof fields.mechanism !== 'string'
    || !Number.isInteger(fields.attempts) || (fields.attempts as number) < 0) return null;
  if (fields.status === 'valid' && !Object.hasOwn(fields, 'value')) return null;
  if (fields.status === 'missing' && typeof fields.reason !== 'string') return null;
  if (fields.issues !== undefined && (!Array.isArray(fields.issues) || fields.issues.some((issue: unknown) => {
    if (!issue || typeof issue !== 'object') return true;
    const value = issue as Record<string, unknown>;
    return ['path', 'keyword', 'message', 'schemaPath'].some((key) => typeof value[key] !== 'string');
  }))) return null;
  const result = { ...fields } as unknown as StructuredResult;
  if (result.status === 'invalid' && !Array.isArray(result.issues)) result.issues = [];
  return result;
}

export interface SteerParams {
  sessionId: string;
  prompt: ContentBlock[];
  /** The app's id for this message (at most 200 characters): sent again in the session, it isn't delivered twice. */
  messageId?: string;
}

export interface SteerResult {
  /** `duplicate`: a message with this `messageId` was already delivered in this session, and this one wasn't. */
  delivery: 'accepted' | 'duplicate';
  runId?: string | null;
  messageId?: string;
  /** `true`: `agneta/steerRead` will say when the engine took this named message in (`steer.read`); absent: none comes. */
  receipt?: boolean;
}

export interface StopParams {
  sessionId: string;
  /** `tool`: once the tool calls in progress have ended, so a call (a build, a write) is never cut in half. Absent: now. */
  after?: 'tool';
  /** With `after: 'tool'`: the longest it waits, in milliseconds (default 600000), before it stops anyway. */
  withinMs?: number;
}

export interface StopResult {
  /** `afterTool`: the turn ends once the calls in `toolCalls` have (or at `withinMs`); `now`: it was cancelled at once. */
  stopping: 'now' | 'afterTool';
  /** The engine's ids of the tool calls the stop waits for. */
  toolCalls?: string[];
}

export interface InstructionsSetParams {
  sessionId: string;
  text: string;
  /** `replace` (the default) sets the instructions; `append` adds a named part. */
  mode?: 'replace' | 'append';
  /** For `append`: a later append with the same key replaces it. Default `app`. */
  key?: string;
}

export interface SetConfigOptionParams {
  sessionId: string;
  configId: string;
  value: string | boolean;
}

export interface SetConfigOptionResult {
  /** The options as they are now: another model may offer other efforts, or none. */
  configOptions?: SessionConfigOption[];
  [key: string]: unknown;
}

export interface SetModeParams {
  sessionId: string;
  modeId: string;
}

export interface SetModelParams {
  sessionId: string;
  modelId: string;
}

// MARK: Notifications from Agneta

export interface QueuedParams {
  sessionId: string;
  /** Place in the queue, from 1. */
  position: number;
  /** What it waits for: the app's own "at once" limit, room on the account, or room in Agneta. */
  waitingFor?: 'app' | 'account' | 'agneta';
}

/**
 * Who ended a session: the user (Stop in Agneta's menu), the engine (it exited), a policy limit Agneta enforced, or
 * Agneta because a contained session's socket or port is no longer served by your app (`reach`, with `reason`).
 */
/** `grant`: a developer script grant (Agneta Dev) ended, its `reason` saying why. */
export type StoppedBy = 'user' | 'engine' | 'limit' | 'reach' | 'grant';

export interface SessionStoppedParams {
  sessionId: string;
  stoppedBy: StoppedBy;
  /** For `limit` when the user's spending limit for the app stopped it (Codex on an API key can't be counted): which, and why. */
  limit?: LimitHit & { reason?: string };
  /** For `reach`: which socket or port your app no longer serves. */
  reason?: string;
}

export interface RateLimitDetails {
  account: string;
  /** The provider's own words. */
  message: string;
  /** UTC, read from the provider's words; null when they give none. */
  resetsAt: string | null;
}

export interface RateLimitedParams extends RateLimitDetails {
  sessionId: string;
}

export interface TraceParams {
  sessionId: string;
  records: TraceRecord[];
  /** The app read too slowly: live delivery stopped. Read on from `after` with `agneta/trace/read`. */
  overflow?: { after: number };
}

// MARK: Traces (docs/DIAGNOSTICS.md)

export type TraceRecordType =
  | 'meta' | 'config' | 'acp' | 'event' | 'engine.message' | 'engine.usage' | 'permission' | 'shell' | 'stderr' | 'lifecycle'
  | 'result' | 'end'
  | (string & {});

interface TraceRecordBase {
  /** Format version, 1. */
  v: number;
  /** Gapless per task, from 1. */
  seq: number;
  /** Wall time, ISO 8601 UTC with microseconds. */
  t: string;
  /** Nanoseconds since the trace was opened or resumed. */
  mono: number;
  /** Agneta's session id. */
  task: string;
  /** 0 before the first prompt, then the turn number. */
  turn: number;
  [key: string]: unknown;
}

export type TraceEventKind =
  | 'init' | 'prompt' | 'text-delta' | 'thinking-delta' | 'tool-call' | 'tool-input' | 'tool-result' | 'model-call'
  | 'usage' | 'plan' | 'turn' | 'rate-limited' | (string & {});

export type PermissionDecision =
  | 'asked-app' | 'allowed-by-policy' | 'refused-by-policy' | 'allowed-by-agneta' | 'cancelled' | (string & {});

/** What a `result` record says happened to a turn's structured result (docs/DIAGNOSTICS.md). */
export type ResultTraceEvent = 'asked' | 'submitted' | 'not-asked' | 'too-late' | 'final' | (string & {});

/** One trace record, discriminated by `type`. Secrets are masked. */
export type TraceRecord =
  | (TraceRecordBase & { type: 'meta' })
  | (TraceRecordBase & { type: 'config'; method?: string; request?: unknown; by?: string })
  | (TraceRecordBase & { type: 'acp'; leg: 'app→agneta' | 'agneta→engine' | 'engine→agneta' | 'agneta→app'; msg: unknown })
  | (TraceRecordBase & { type: 'event'; kind: TraceEventKind })
  | (TraceRecordBase & { type: 'engine.message' })
  | (TraceRecordBase & { type: 'engine.usage' })
  | (TraceRecordBase & { type: 'permission'; decision: PermissionDecision })
  | (TraceRecordBase & { type: 'shell'; command?: string; cwd?: string; ms?: number })
  | (TraceRecordBase & { type: 'stderr' })
  | (TraceRecordBase & { type: 'lifecycle'; event: string })
  | (TraceRecordBase & { type: 'result'; event: ResultTraceEvent })
  | (TraceRecordBase & { type: 'end' });

export interface TraceReadParams {
  sessionId: string;
  /** The last sequence number already read (0 for the start). */
  after?: number;
  /** Record types; without it, all but `acp`. */
  types?: TraceRecordType[];
  /** Up to 5,000 a page (default 500). */
  limit?: number;
}

export interface TraceReadResult {
  records: TraceRecord[];
  /** The `after` for the next page, or null. */
  next: number | null;
  /** Nothing more to read now. */
  complete: boolean;
}

// MARK: The method map

/** Every request an app may send, with its params and result. */
export interface AgnetaRequests {
  'agneta/catalog': { params: Record<string, never>; result: Catalog };
  'agneta/setup': { params: SetupParams; result: { shown: boolean } };
  'agneta/pair': { params: PairParams; result: PairResult };
  'initialize': { params: InitializeParams; result: InitializeResult };
  'agneta/leave': { params: { ifIdle: 'stay' | 'quit' }; result: Record<string, never> };
  'agneta/access': { params: Record<string, never>; result: Access };
  'agneta/requestAccess': { params: RequestAccessParams; result: RequestAccessResult };
  'session/new': { params: NewSessionParams; result: SessionResult };
  'session/load': { params: LoadSessionParams; result: SessionResult };
  'agneta/fork': { params: ForkParams; result: SessionResult };
  'session/prompt': { params: PromptParams; result: PromptResult };
  'session/close': { params: { sessionId: string }; result: Record<string, unknown> };
  'session/set_config_option': { params: SetConfigOptionParams; result: SetConfigOptionResult };
  'session/set_mode': { params: SetModeParams; result: Record<string, unknown> };
  'session/set_model': { params: SetModelParams; result: Record<string, unknown> };
  'agneta/steer': { params: SteerParams; result: SteerResult };
  'agneta/stop': { params: StopParams; result: StopResult };
  'agneta/instructions/set': { params: InstructionsSetParams; result: Record<string, unknown> };
  'agneta/trace/read': { params: TraceReadParams; result: TraceReadResult };
}

export type AgnetaMethod = keyof AgnetaRequests;

/** The notification an app may send. */
export interface AppNotifications {
  'session/cancel': { sessionId: string };
}

/** Every notification Agneta sends an app. */
export interface AgnetaNotifications {
  'session/update': SessionNotification;
  'agneta/pairingCode': PairingCodeParams;
  'agneta/pairingWait': PairingWaitParams;
  'agneta/catalogChanged': { catalog: Catalog };
  'agneta/accessChanged': { access: Access };
  'agneta/queued': QueuedParams;
  'agneta/sessionStopped': SessionStoppedParams;
  'agneta/rateLimited': RateLimitedParams;
  /** The engine took a named steering message in, as its own records show (`steer.read`). */
  'agneta/steerRead': { sessionId: string; messageId: string };
  'agneta/trace': TraceParams;
}

/** The requests Agneta sends an app. */
export interface AgnetaClientRequests {
  'session/request_permission': { params: RequestPermissionRequest; result: RequestPermissionResponse };
}

/** The ACP protocol version Agneta speaks. */
export const protocolVersion = 1;

/**
 * Release and development builds of Agneta: their ports, the URLs that open them, their bundle identifiers, where the
 * user gets them, and Homebrew's command (releases only). docs/APP_PROTOCOL.md, Getting Agneta.
 */
export const builds = {
  release: {
    name: 'Agneta', port: 47321, openURL: 'agneta://open', bundleIdentifier: 'com.objectivecoder.agneta',
    installURL: 'https://agneta.dahlbom.io/get/', homebrew: 'brew install olofd/tap/agneta'
  },
  dev: {
    name: 'Agneta Dev', port: 47331, openURL: 'agneta-dev://open', bundleIdentifier: 'com.objectivecoder.agneta.dev',
    installURL: 'https://github.com/olofd/agneta#build-and-run', homebrew: null
  }
} as const;

export type Build = keyof typeof builds;
