// Types for the part of vendor/origin-identity.js this server uses (the JS file's own JSDoc doesn't
// type-check under this project's settings). Keep in step when the vendored file is updated.

/** Who a token belongs to, from introspection. */
export interface Identity {
  userId: number;
  /** The id this app knows the person by; differs from userId after a merge. Key app data on it. */
  appSub?: string;
  /** Origin accounts merged into this one. */
  mergedFrom?: string[];
  username: string;
  displayName: string | null;
  canWrite: boolean;
  /** Name of the API key in use, or null for a signed-in person. */
  apiKey: string | null;
  /** Only once the person verified it. */
  email: string | null;
  /** This app's own user id for the account, when an admin linked one. */
  appUserId: string | null;
}

export class IdentityError extends Error {
  code: string;
  status?: number;
}

export class OriginIdentity {
  constructor(options: { url?: string; publicUrl?: string; clientId: string; clientSecret?: string; cacheSeconds?: number; fetch?: typeof globalThis.fetch });
  /** null when the token isn't valid for this app; throws when identity can't be reached. */
  introspect(token: string): Promise<Identity | null>;
  forget(token: string): void;
  /** POST /api/oauth/<path>, with the client secret when `secret` is set. */
  post(path: string, form: Record<string, string>, secret?: boolean): Promise<Record<string, unknown>>;
}
