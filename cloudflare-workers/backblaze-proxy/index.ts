import { AwsClient } from "aws4fetch";

// How many times to re-sign and retry an upstream request that came back
// 403/5xx. B2 intermittently rejects otherwise-valid signed reads; without a
// retry a single bad roll surfaces in the UI as a permanently broken clip,
// because the failure is never cached and every cold request rolls again.
const UPSTREAM_ATTEMPTS = 3;

const IMMUTABLE_TTL = 2592000;

// Every object is immutable except the map-asset pointer, which moves each
// time a new CS2 build is published; the edge and the browser must both let
// go of it within a minute.
const MUTABLE_TTL: Record<string, number> = { "maps/latest.json": 60 };

// Nothing from the client request is forwarded to B2. Every header we sign is
// a header Cloudflare may rewrite between sign() and fetch() — which B2 then
// reads as SignatureDoesNotMatch and answers 403. B2 needs none of them:
// Range is served out of the cached full 200, and conditionals would only
// defeat the edge cache. It also keeps the viewer's session cookie, UA and
// referer from being shipped to Backblaze on every clip view.
async function signedFetch(
  method: string,
  url: string,
  env: { S3_ACCESS_KEY: string; S3_SECRET: string },
  ttl: number,
): Promise<Response> {
  const client = new AwsClient({
    accessKeyId: env.S3_ACCESS_KEY,
    secretAccessKey: env.S3_SECRET,
    service: "s3",
  });

  let response: Response | null = null;
  for (let attempt = 0; attempt < UPSTREAM_ATTEMPTS; attempt++) {
    // Retries must carry a unique query param or they are not retries at all:
    // every attempt shares one Cloudflare cache key, so a cached 403 would be
    // replayed from the edge three times without B2 ever being asked again.
    // S3 ignores unrecognized query params, and signing the busted URL keeps
    // the signature valid.
    const target =
      attempt === 0
        ? url
        : `${url}?x-5stack-retry=${attempt}-${crypto.randomUUID()}`;
    const signed = await client.sign(target, {
      method,
      headers: new Headers(),
    });
    response = await fetch(signed.url, {
      method: signed.method,
      headers: signed.headers,
      cf: {
        cacheEverything: true,
        // 4xx must not be pinned: B2 has no ListBucket grant on our key, so a
        // transient denial and a genuinely missing object both arrive as 403,
        // and caching either one would outlive the condition that caused it.
        cacheTtlByStatus: { "200-299": ttl, "400-499": 0, "500-599": 0 },
      },
    });
    if (response.status !== 403 && response.status < 500) {
      return response;
    }
    // The last attempt is what the client gets, so its body has to survive:
    // handing a cancelled body to a new Response throws, and the client sees
    // Cloudflare's 1101 instead of the 403.
    if (attempt < UPSTREAM_ATTEMPTS - 1) {
      await response.body?.cancel();
    }
  }
  return response!;
}

// Under /demo* because that is the one route every deployment of this worker
// has had; the panel's settings page and ./backblaze-proxy.sh read it.
const HEALTH_PATH = "/demo/_health";

// What Backblaze answers when the key ID or secret itself is wrong, as opposed
// to a key that works but may not read or list a particular object.
const REJECTED_KEY_CODES = new Set([
  "InvalidAccessKeyId",
  "SignatureDoesNotMatch",
  "InvalidSecurity",
  "InvalidToken",
]);

async function health(env: {
  S3_ACCESS_KEY: string;
  S3_SECRET: string;
  BUCKET_NAME: string;
  S3_ENDPOINT: string;
}): Promise<Response> {
  let bucket: "ok" | "rejected" | "misconfigured" | "unreachable" = "ok";
  let code: string | null = null;

  if (
    !env.BUCKET_NAME ||
    !env.S3_ENDPOINT ||
    !env.S3_ACCESS_KEY ||
    !env.S3_SECRET
  ) {
    bucket = "misconfigured";
  } else {
    try {
      const client = new AwsClient({
        accessKeyId: env.S3_ACCESS_KEY,
        secretAccessKey: env.S3_SECRET,
        service: "s3",
      });
      const signed = await client.sign(
        `https://${env.BUCKET_NAME}.${env.S3_ENDPOINT}/.5stack-health`,
        { method: "GET", headers: new Headers() },
      );
      const response = await fetch(signed.url, {
        method: signed.method,
        headers: signed.headers,
      });
      const body = await response.text();
      code = /<Code>([^<]+)</.exec(body)?.[1] ?? String(response.status);
      if (REJECTED_KEY_CODES.has(code)) {
        bucket = "rejected";
      }
    } catch {
      bucket = "unreachable";
    }
  }

  return Response.json(
    {
      ok: bucket === "ok",
      worker: "5stack-backblaze-proxy",
      // 2: types pinned by extension and keys that resolve elsewhere refused.
      // 3: uploaded demos only on a signed link.
      // The panel's settings call an older worker out of date.
      version: "3",
      bucket,
      code,
    },
    {
      headers: {
        "Access-Control-Allow-Origin": "*",
        "Cache-Control": "no-store",
      },
    },
  );
}

const VIEW_FRACTION = 0.5;
const BOT_UA =
  /bot|crawl|spider|facebookexternalhit|slack|discord|telegram|whatsapp|preview|unfurl|embed|scrape|metainspector|skype|vkshare|redditbot|pinterest|googlebot|bingbot/i;

// Whether a served response spans the file's VIEW_FRACTION mark, decided from
// Content-Range rather than by counting bytes through the stream. Counting
// meant piping every byte of an 18 MB clip through JS, which is what pushed
// the Worker over its CPU limit; this reads three numbers off a header.
// Tail seeks and end-of-file moov probes still do not qualify. Repeat beacons
// are deduped API-side per viewer.
function spansViewThreshold(status: number, headers: Headers): boolean {
  if (status === 200) {
    return true;
  }
  const contentRange = headers.get("content-range");
  if (!contentRange) {
    return false;
  }
  const match = /^bytes\s+(\d+)-(\d+)\/(\d+)$/.exec(contentRange.trim());
  if (!match) {
    return false;
  }
  const start = Number(match[1]);
  const end = Number(match[2]);
  const total = Number(match[3]);
  if (!Number.isFinite(total) || total <= 0) {
    return false;
  }
  const threshold = total * VIEW_FRACTION;
  return start <= threshold && end >= threshold;
}

async function viewerKey(request: Request): Promise<string> {
  const ip = request.headers.get("cf-connecting-ip") ?? "";
  const ua = request.headers.get("user-agent") ?? "";
  const digest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(`${ip}\n${ua}`),
  );
  return Array.from(new Uint8Array(digest).slice(0, 16))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

// Whether this request is a viewable clip stream we should track. The
// actual increment is gated on what the response spans (see
// spansViewThreshold).
function shouldTrackView(
  request: Request,
  url: URL,
  key: string | null,
  env: { API_URL?: string },
): boolean {
  if (!env.API_URL || request.method !== "GET" || !key) {
    return false;
  }
  if (!/^clips\/.+\.mp4$/.test(key)) {
    return false;
  }
  if (
    url.searchParams.get("dl") === "1" ||
    url.searchParams.get("download") === "1" ||
    url.searchParams.get("noview") === "1"
  ) {
    return false;
  }
  if (BOT_UA.test(request.headers.get("user-agent") ?? "")) {
    return false;
  }
  return true;
}

function registerView(
  request: Request,
  key: string,
  env: { S3_SECRET: string; API_URL?: string },
  ctx: ExecutionContext,
) {
  ctx.waitUntil(
    viewerKey(request)
      .then((clientKey) =>
        fetch(`${env.API_URL!.replace(/\/+$/, "")}/clip-views/play`, {
          method: "POST",
          headers: {
            "content-type": "application/json",
            authorization: `Bearer ${env.S3_SECRET}`,
          },
          body: JSON.stringify({ file: key, clientKey }),
        }),
      )
      .catch(() => {}),
  );
}

// `noview` only decides whether the request is counted, and `exp`/`sig` only
// whether it is allowed, so they stay out of the cache key: the clip player's
// marked warm-up of the next clip, the unmarked play and every signed link to
// a file share the single copy fetched from B2. Filtered on the raw query so
// the other parameters keep the exact encoding existing cache entries were
// stored under.
const UNCACHED_PARAMS = new Set(["noview", "exp", "sig"]);

function cacheableUrl(url: URL): string {
  if (![...UNCACHED_PARAMS].some((param) => url.searchParams.has(param))) {
    return url.toString();
  }
  const query = url.search
    .slice(1)
    .split("&")
    .filter((part) => !UNCACHED_PARAMS.has(part.split("=")[0]))
    .join("&");
  return `${url.origin}${url.pathname}${query ? `?${query}` : ""}`;
}

// Clips and utility lineup files are private to who may see them, and the
// worker cannot tell from a key whose they are. The api's computed fields
// sign a link, for rows the viewer may read, with a key derived from
// S3_SECRET (api FileUrlSigningService, file_url_signature.sql), so a file
// under clips/ is served only on a signed link that has not run out.
//
// Only with REQUIRE_SIGNED_CLIPS=1, which ./backblaze-proxy.sh sets once it has
// seen the panel's api sign with this S3_SECRET: in front of an api that does
// not, every clip would be refused.
const SIGNED_PREFIX = "clips/";
const FILE_URL_KEY_LABEL = "5stack-file-url-v1";

// What 5stack reads through the worker without a signed link: a game server's
// demos and the playback of any demo (api demo_url / playback_url, as
// /demo?file=), map assets (api MapAssetsService.MAPS_HOST, the web's map
// loaders) and the landing page's media (web LandingInstallVideo, docs).
// Everything else, from event media and chat attachments to demo uploads and
// scan reports, is served by the api after its own checks, so the worker answers
// it only on a signed link. clips/ is signed too, once REQUIRE_SIGNED_CLIPS says
// the panel's api signs them.
const UNSIGNED_PREFIXES = ["demos/", "maps/", "landing/"];
// Demos and playback stored before api#262 (2026-05-29) under
// <match>/<map>/demos/<file> and <match>/<match map>/playback/<file>: their
// rows still link these keys, and nothing moved them.
const LEGACY_DEMO_KEY =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/(demos|playback)\/[A-Za-z0-9._-]+$/;

// A demo somebody uploaded keeps the random name its upload had, where a game
// server names its own after the match. FACEIT's come this way and hold what
// both teams said, so the api gives a link only to who may download one (api
// can_download_demos.sql). Nothing in the key tells them from Valve's, whose
// links it signs for everyone.
const UPLOADED_DEMO =
  /^demos\/[0-9a-f-]{36}\/[0-9a-f-]{36}\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.dem$/i;

const fileUrlKeys = new Map<string, Promise<CryptoKey>>();

function fileUrlKey(secret: string): Promise<CryptoKey> {
  let key = fileUrlKeys.get(secret);
  if (!key) {
    key = (async () => {
      const encoder = new TextEncoder();
      const bucketKey = await crypto.subtle.importKey(
        "raw",
        encoder.encode(secret),
        { name: "HMAC", hash: "SHA-256" },
        false,
        ["sign"],
      );
      const derived = await crypto.subtle.sign(
        "HMAC",
        bucketKey,
        encoder.encode(FILE_URL_KEY_LABEL),
      );
      return crypto.subtle.importKey(
        "raw",
        derived,
        { name: "HMAC", hash: "SHA-256" },
        false,
        ["verify"],
      );
    })();
    fileUrlKeys.set(secret, key);
  }
  return key;
}

function requiresSignature(key: string, signedClips: boolean): boolean {
  if (UPLOADED_DEMO.test(key)) {
    return true;
  }
  if (
    UNSIGNED_PREFIXES.some((prefix) => key.startsWith(prefix)) ||
    LEGACY_DEMO_KEY.test(key)
  ) {
    return false;
  }
  return signedClips || !key.startsWith(SIGNED_PREFIX);
}

// B2 is asked for whatever the upstream URL resolves to, so a key that would
// resolve to something else (dot or empty segments, backslashes, escapes, a
// smuggled ?) names another object than the one its prefix says: it could get
// past the signature on clips/ or the type pinned for its extension. No key the
// api writes looks like this, so every request for one is refused.
function nonCanonical(key: string): boolean {
  if (
    key.includes("\\") ||
    key.split("/").some((part) => part === "" || part === "." || part === "..")
  ) {
    return true;
  }
  try {
    return (
      decodeURIComponent(new URL(`https://bucket.invalid/${key}`).pathname) !==
      `/${key}`
    );
  } catch {
    return true;
  }
}

async function signatureValid(
  url: URL,
  key: string,
  secret: string,
): Promise<boolean> {
  const exp = url.searchParams.get("exp") ?? "";
  const sig = url.searchParams.get("sig") ?? "";
  if (
    !secret ||
    !/^\d{1,12}$/.test(exp) ||
    Number(exp) * 1000 < Date.now() ||
    !/^[A-Za-z0-9_-]{43}$/.test(sig)
  ) {
    return false;
  }
  // crypto.subtle.verify compares in constant time.
  return crypto.subtle.verify(
    "HMAC",
    await fileUrlKey(secret),
    base64urlToBytes(sig),
    new TextEncoder().encode(`${key}\n${exp}`),
  );
}

// An object is served as the type its extension names, from this list, never
// the type it was stored with: some uploads stored the uploader's own label,
// and this hostname shares the panel's cookie domain. Anything else is a
// download.
const TYPE_BY_EXTENSION = new Map([
  ["png", "image/png"],
  ["jpg", "image/jpeg"],
  ["jpeg", "image/jpeg"],
  ["webp", "image/webp"],
  ["gif", "image/gif"],
  ["mp4", "video/mp4"],
  ["webm", "video/webm"],
  ["mp3", "audio/mpeg"],
  ["json", "application/json"],
]);

function pinContentType(headers: Headers, key: string) {
  headers.set("X-Content-Type-Options", "nosniff");
  const extension = /\.([A-Za-z0-9]+)$/.exec(key)?.[1].toLowerCase();
  const type = extension ? TYPE_BY_EXTENSION.get(extension) : undefined;
  if (type) {
    headers.set("Content-Type", type);
    return;
  }
  headers.set("Content-Type", "application/octet-stream");
  headers.set(
    "Content-Disposition",
    (headers.get("Content-Disposition") ?? "attachment").replace(
      /^inline/i,
      "attachment",
    ),
  );
}

// Decorates a response on its way to the client: mp4 Content-Type fix, the
// pinned type, the CORS headers, the view beacon, and no-store on anything but a
// 2xx. The body is never read or rewritten here.
function clientResponse(
  source: Response,
  opts: {
    isHead: boolean;
    key: string;
    track: boolean;
    request: Request;
    env: { S3_SECRET: string; API_URL?: string };
    ctx: ExecutionContext;
  },
): Response {
  const headers = new Headers(source.headers);
  if (!source.ok) {
    headers.set("Cache-Control", "no-store");
  }
  if (/\.mp4$/i.test(opts.key)) {
    // B2 stored old clips as binary/octet-stream; players refuse non-video/*.
    headers.set("Content-Type", "video/mp4");
  }
  if (source.ok) {
    pinContentType(headers, opts.key);
  }
  if (!headers.has("Accept-Ranges")) {
    headers.set("Accept-Ranges", "bytes");
  }
  // For the origin that asks now: a cached copy can carry another one's.
  headers.delete("Access-Control-Allow-Credentials");
  for (const [name, value] of Object.entries(
    corsHeaders(opts.request.headers.get("Origin")),
  )) {
    headers.set(name, value);
  }
  if (opts.track && spansViewThreshold(source.status, headers)) {
    registerView(opts.request, opts.key, opts.env, opts.ctx);
  }
  // A HEAD keeps the headers (Content-Length included, per spec) and drops the
  // body without reading it.
  if (opts.isHead) {
    opts.ctx.waitUntil(source.body?.cancel() ?? Promise.resolve());
    return new Response(null, {
      status: source.status,
      statusText: source.statusText,
      headers,
    });
  }
  // The body is handed straight through. Nothing inspects, slices or copies
  // it: range slicing is the cache layer's job now (see the cache.match on the
  // hot path), which is native and costs the Worker no CPU.
  return new Response(source.body, {
    status: source.status,
    statusText: source.statusText,
    headers,
  });
}

// Path-style (/clips/<user>/<uuid>.mp4) or query-style (?file=<key>).
function resolveKey(url: URL): string | null {
  const fromQuery = url.searchParams.get("file");
  if (fromQuery) {
    // Older callers built `?file=foo.mp4?dl=1` which parses as
    // file=foo.mp4?dl=1; drop anything past the first `?`.
    const cleaned = fromQuery.split("?")[0];
    return cleaned ? decodeURIComponent(cleaned) : null;
  }
  const fromPath = url.pathname.replace(/^\/+/, "");
  return fromPath ? decodeURIComponent(fromPath) : null;
}

export default {
  async fetch(
    request: Request,
    env: {
      S3_ACCESS_KEY: string;
      S3_SECRET: string;
      BUCKET_NAME: string;
      S3_ENDPOINT: string;
      API_URL?: string;
      REQUIRE_SIGNED_CLIPS?: string;
    },
    ctx: ExecutionContext,
  ) {
    const reqOrigin = request.headers.get("Origin");

    if (request.method === "OPTIONS") {
      return new Response(null, {
        status: 204,
        headers: corsHeaders(reqOrigin),
      });
    }

    if (request.method === "PUT") {
      return handleUpload(request, env, reqOrigin);
    }

    if (!["GET", "HEAD"].includes(request.method)) {
      return new Response(null, {
        status: 405,
        statusText: "Method Not Allowed",
      });
    }

    const url = new URL(request.url);
    if (url.pathname === HEALTH_PATH) {
      return health(env);
    }

    const key = resolveKey(url);
    if (key && nonCanonical(key)) {
      return new Response("forbidden", {
        status: 403,
        headers: { ...corsHeaders(reqOrigin), "Cache-Control": "no-store" },
      });
    }
    // Before the cache: a copy of the file is there for every signed link.
    if (
      key &&
      requiresSignature(key, env.REQUIRE_SIGNED_CLIPS === "1") &&
      !(await signatureValid(url, key, env.S3_SECRET))
    ) {
      return new Response("forbidden", {
        status: 403,
        headers: { ...corsHeaders(reqOrigin), "Cache-Control": "no-store" },
      });
    }

    const track = shouldTrackView(request, url, key, env);
    const rangeHeader =
      request.method === "GET" ? request.headers.get("range") : null;

    // The edge cache stores one full 200 per object. Range requests are sliced
    // out of it by cache.match itself — Cloudflare honours Range on a Cache API
    // lookup and builds the 206 natively, so the Worker never touches a byte of
    // video. Doing that slicing in JS is what burned 170-680ms of CPU per clip
    // request and got the Worker killed mid-stream ("exceeded CPU time limit"),
    // which browsers report as ERR_HTTP2_PROTOCOL_ERROR / ERR_QUIC_PROTOCOL_ERROR.
    //
    // Origin is in the cache key, yet one origin's copy has turned up under
    // another's. So clientResponse sets the CORS headers and never trusts the
    // stored ones.
    const cache = caches.default;
    const cacheUrl = `${cacheableUrl(url)}#origin=${reqOrigin ?? ""}`;
    const cacheKey = new Request(cacheUrl, { method: "GET" });
    const isHead = request.method === "HEAD";
    const lookupKey = rangeHeader
      ? new Request(cacheUrl, {
          method: "GET",
          headers: { Range: rangeHeader },
        })
      : cacheKey;
    const cached = await cache.match(lookupKey);
    if (cached) {
      return clientResponse(cached, {
        isHead,
        key: key ?? "",
        track,
        request,
        env,
        ctx,
      });
    }

    if (!key) {
      return new Response("No file provided", {
        status: 400,
        headers: { "Cache-Control": "no-store" },
      });
    }

    if (!env.BUCKET_NAME || !env.S3_ENDPOINT) {
      return new Response(
        "Worker misconfigured: BUCKET_NAME / S3_ENDPOINT not set",
        { status: 500, headers: { "Cache-Control": "no-store" } },
      );
    }
    if (!env.S3_ACCESS_KEY || !env.S3_SECRET) {
      return new Response(
        "Worker misconfigured: S3_ACCESS_KEY / S3_SECRET not set",
        { status: 500, headers: { "Cache-Control": "no-store" } },
      );
    }

    // Always the full object, never a Range: one 200 per object is fetched from
    // B2 and cached, and every later range is served out of that one copy. This
    // is what keeps B2 egress and transactions flat no matter how many range
    // requests a player makes.
    const ttl = MUTABLE_TTL[key] ?? IMMUTABLE_TTL;
    const upstream = await signedFetch(
      "GET",
      `https://${env.BUCKET_NAME}.${env.S3_ENDPOINT}/${key}`,
      env,
      ttl,
    );

    const headers = new Headers(upstream.headers);

    const requestedNameRaw = url.searchParams.get("name") ?? "";
    let requestedName = requestedNameRaw;
    try {
      requestedName = decodeURIComponent(requestedNameRaw);
    } catch {
      requestedName = requestedNameRaw;
    }
    const fallbackName = key.split("/").pop() ?? key;
    const sanitize = (s: string) => s.replace(/[\\\/"\r\n]/g, "").trim();
    const filename =
      sanitize(requestedName) || sanitize(fallbackName) || "clip.mp4";

    // Default to inline so pasting a clip URL plays in the browser;
    // ?dl=1 opts into attachment.
    const wantDownload =
      url.searchParams.get("dl") === "1" ||
      url.searchParams.get("download") === "1";
    headers.set(
      "Content-Disposition",
      `${wantDownload ? "attachment" : "inline"}; filename="${filename}"`,
    );

    if (!headers.has("Accept-Ranges")) {
      headers.set("Accept-Ranges", "bytes");
    }
    // Long browser cache for a file B2 served — second view of a clip serves
    // from the user's disk cache and never hits the Worker. Only for a 200: a
    // miss can be an upload still finishing, and a browser would keep it.
    if (upstream.status === 200) {
      headers.set(
        "Cache-Control",
        ttl === IMMUTABLE_TTL
          ? `public, max-age=${IMMUTABLE_TTL}, immutable`
          : `public, max-age=${ttl}`,
      );
    }
    // clientResponse sets these again. They stay on the stored copy for a worker
    // version that still answers with them, during a deploy or after a rollback.
    for (const [k, v] of Object.entries(corsHeaders(reqOrigin))) {
      headers.set(k, v);
    }

    if (/\.mp4$/i.test(key)) {
      // Stored on the cached copy, not patched on the way out, so range hits
      // served straight from cache carry it too.
      headers.set("Content-Type", "video/mp4");
    }
    if (upstream.status === 200) {
      pinContentType(headers, key);
    }

    const stored = new Response(upstream.body, {
      headers,
      status: upstream.status,
      statusText: upstream.statusText,
    });

    if (upstream.status !== 200) {
      return clientResponse(stored, { isHead, key, track, request, env, ctx });
    }

    // clone() rather than a manual tee: one branch fills the cache, the other
    // answers this request. A miss costs one full pass; every subsequent range
    // is served natively out of the stored object.
    ctx.waitUntil(cache.put(cacheKey, stored.clone()).catch(() => {}));

    // This request is answered with the whole object even if it asked for a
    // range. Serving a 200 to a Range request is explicitly allowed, and it
    // avoids slicing in JS on the one path where the cache can't do it yet.
    // Players re-request ranges afterwards and those hit the warm cache.
    return clientResponse(stored, { isHead, key, track, request, env, ctx });
  },
};

// Every write is still individually authorized by the API-minted HMAC token
// below; the prefix list only bounds which trees are writable at all.
// NOTE: a prefix here is necessary but NOT sufficient — the request only
// reaches the worker if one of its routes (ROUTE_PATHS in backblaze-proxy.sh)
// matches its path.
const UPLOAD_PREFIXES = ["demo-uploads/", "events/", "news/"];
// B2 multipart part ceiling we accept; the API chunks at 64MiB so anything
// larger is a malformed/abusive request.
const MAX_PART_BYTES = 64 * 1024 * 1024;
// S3 assembles at most this many parts into one object.
const MAX_PARTS = 10_000;
// A token from an api older than sized tokens (no `v`) is honoured only if it
// expires before this, under the old per-part limit; every panel's api must be
// updated by then.
const LEGACY_TOKEN_CUTOFF = Date.parse("2026-12-15T00:00:00Z");

async function handleUpload(
  request: Request,
  env: {
    S3_ACCESS_KEY: string;
    S3_SECRET: string;
    BUCKET_NAME: string;
    S3_ENDPOINT: string;
  },
  reqOrigin: string | null,
): Promise<Response> {
  const url = new URL(request.url);
  const key = url.pathname.replace(/^\/+/, "");
  const partNumber = url.searchParams.get("partNumber");
  const uploadId = url.searchParams.get("uploadId");
  const token = url.searchParams.get("token");

  if (
    !UPLOAD_PREFIXES.some((prefix) => key.startsWith(prefix)) ||
    !partNumber ||
    !uploadId ||
    !token
  ) {
    return new Response("forbidden", {
      status: 403,
      headers: corsHeaders(reqOrigin),
    });
  }
  if (
    !env.BUCKET_NAME ||
    !env.S3_ENDPOINT ||
    !env.S3_ACCESS_KEY ||
    !env.S3_SECRET
  ) {
    return new Response("Worker misconfigured", {
      status: 500,
      headers: corsHeaders(reqOrigin),
    });
  }

  // Authorize the part write: the API mints this token (HMAC over the key,
  // uploadId, upload size and part size, keyed on the shared S3_SECRET) only
  // for authenticated uploaders. Without this check the worker would sign
  // arbitrary writes for anyone with a valid uploadId.
  const upload = await verifyUploadToken(env.S3_SECRET, token, key, uploadId);
  const part = /^[1-9]\d{0,4}$/.test(partNumber) ? Number(partNumber) : 0;
  const partCount = upload?.sized
    ? Math.ceil(upload.size / upload.chunk)
    : MAX_PARTS;
  if (!upload || part === 0 || part > partCount) {
    return new Response("forbidden", {
      status: 403,
      headers: corsHeaders(reqOrigin),
    });
  }

  // Each part is exactly its share of the size the upload was opened for, so
  // the parts can only ever add up to that size. A token from an api that
  // predates sized tokens keeps the old limit: any part up to MAX_PART_BYTES.
  const contentLengthRaw = request.headers.get("content-length");
  if (
    !contentLengthRaw ||
    (upload.sized
      ? contentLengthRaw !==
        String(Math.min(upload.chunk, upload.size - (part - 1) * upload.chunk))
      : !/^\d+$/.test(contentLengthRaw) ||
        Number(contentLengthRaw) > MAX_PART_BYTES)
  ) {
    return new Response("invalid content-length", {
      status: 413,
      headers: corsHeaders(reqOrigin),
    });
  }

  const target = `https://${env.BUCKET_NAME}.${env.S3_ENDPOINT}/${key}?partNumber=${encodeURIComponent(
    partNumber,
  )}&uploadId=${encodeURIComponent(uploadId)}`;

  const signed = await new AwsClient({
    accessKeyId: env.S3_ACCESS_KEY,
    secretAccessKey: env.S3_SECRET,
    service: "s3",
  }).sign(target, {
    method: "PUT",
    headers: { "x-amz-content-sha256": "UNSIGNED-PAYLOAD" },
  });

  const headers = new Headers(signed.headers);
  headers.set("content-length", contentLengthRaw);

  const upstream = await fetch(target, {
    method: "PUT",
    headers,
    body: request.body,
  });

  const responseHeaders = new Headers(corsHeaders(reqOrigin));
  const etag = upstream.headers.get("etag");
  if (etag) {
    responseHeaders.set("ETag", etag);
  }

  if (upstream.ok) {
    return new Response(null, {
      status: upstream.status,
      headers: responseHeaders,
    });
  }
  return new Response(await upstream.text(), {
    status: upstream.status,
    statusText: upstream.statusText,
    headers: responseHeaders,
  });
}

function base64urlToBytes(value: string): Uint8Array {
  const b64 = value.replace(/-/g, "+").replace(/_/g, "/");
  const padded = b64.padEnd(Math.ceil(b64.length / 4) * 4, "=");
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

// Verifies the API-minted token: HMAC-SHA256 over the `payload` segment, then
// confirms the payload is bound to this exact key+uploadId and not expired,
// and answers with the upload's size and part size it names. A token naming
// either size is sized, with or without `v` (an api once minted them without
// it), and `v` may only be 2. One naming neither and without `v` is from an api
// older than sized tokens: one worker can serve several panels, not all of them
// updated, so it is honoured until the cutoff.
// crypto.subtle.verify is constant-time, avoiding signature-timing leaks.
async function verifyUploadToken(
  secret: string,
  token: string,
  key: string,
  uploadId: string,
): Promise<
  { sized: true; size: number; chunk: number } | { sized: false } | null
> {
  const dot = token.lastIndexOf(".");
  if (dot <= 0) return null;
  const message = token.slice(0, dot);
  const signature = token.slice(dot + 1);

  let signatureBytes: Uint8Array;
  let payloadBytes: Uint8Array;
  try {
    signatureBytes = base64urlToBytes(signature);
    payloadBytes = base64urlToBytes(message);
  } catch {
    return null;
  }

  const cryptoKey = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["verify"],
  );
  const valid = await crypto.subtle.verify(
    "HMAC",
    cryptoKey,
    signatureBytes,
    new TextEncoder().encode(message),
  );
  if (!valid) return null;

  let payload: {
    v?: unknown;
    k?: unknown;
    u?: unknown;
    exp?: unknown;
    s?: unknown;
    c?: unknown;
  };
  try {
    payload = JSON.parse(new TextDecoder().decode(payloadBytes));
  } catch {
    return null;
  }
  if (payload.k !== key || payload.u !== uploadId) return null;
  if (typeof payload.exp !== "number" || payload.exp * 1000 < Date.now()) {
    return null;
  }
  const size = payload.s;
  const chunk = payload.c;
  if (payload.v === undefined && size === undefined && chunk === undefined) {
    return payload.exp * 1000 <= LEGACY_TOKEN_CUTOFF ? { sized: false } : null;
  }
  if (
    (payload.v !== undefined && payload.v !== 2) ||
    typeof size !== "number" ||
    typeof chunk !== "number" ||
    !Number.isSafeInteger(size) ||
    !Number.isSafeInteger(chunk) ||
    size <= 0 ||
    chunk <= 0 ||
    chunk > MAX_PART_BYTES ||
    Math.ceil(size / chunk) > MAX_PARTS
  ) {
    return null;
  }
  return { sized: true, size, chunk };
}

function corsHeaders(reqOrigin: string | null): Record<string, string> {
  // Reflect the request's Origin so credentialed fetches (which can't
  // accept Allow-Origin: *) work. Non-CORS requests (no Origin header)
  // fall back to `*` — same as before, keeps anon <video>/<a> usage
  // unchanged. Vary: Origin keeps shared caches from leaking the wrong
  // value to a different origin.
  const allowOrigin = reqOrigin ?? "*";
  const headers: Record<string, string> = {
    "Access-Control-Allow-Origin": allowOrigin,
    "Access-Control-Allow-Methods": "GET, HEAD, PUT, OPTIONS",
    "Access-Control-Allow-Headers":
      "Range, If-Range, Content-Type, Content-Length",
    "Access-Control-Expose-Headers":
      "Accept-Ranges, Content-Length, Content-Range, Content-Type, ETag, Last-Modified",
    Vary: "Origin",
  };
  if (allowOrigin !== "*") {
    headers["Access-Control-Allow-Credentials"] = "true";
  }
  return headers;
}
