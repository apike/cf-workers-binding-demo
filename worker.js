// The probe Worker. footgun.sh uploads this once per binding type, using the
// limited token. It reports what it could reach through whichever binding it
// was given. The URL is guarded by a random path so the results are not public.
export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname !== "/" + env.NONCE) {
      return new Response("not found\n", { status: 404 });
    }

    const out = { row: env.ROW };
    try {
      if (env.BUCKET) {
        const object = await env.BUCKET.get("canary.txt");
        out.read = object ? await object.text() : null;
        await env.BUCKET.put("written-by-worker.txt", "written through the binding");
        out.wrote = true;
      }
      if (env.KV) {
        out.read = await env.KV.get("canary");
      }
      if (env.DB) {
        out.read = await env.DB.prepare("SELECT note FROM canary").first("note");
      }
      if (env.QUEUE) {
        await env.QUEUE.send({ canary: true });
        out.sent = true;
      }
      if (env.PRIVATE) {
        const response = await env.PRIVATE.fetch("https://private.invalid/");
        out.read = await response.text();
      }
      if (env.VECTORS) {
        const details = await env.VECTORS.describe();
        out.read = "index reached: " + JSON.stringify(details);
      }
      if (env.OBJECT) {
        const stub = env.OBJECT.get(env.OBJECT.idFromName("canary"));
        const response = await stub.fetch("https://object.invalid/");
        out.read = await response.text();
      }
      if (env.SECRET) {
        // The secret is a canary string that setup created for this test.
        out.read = await env.SECRET.get();
      }
      if (env.HYPERDRIVE) {
        // Never return the connection string itself: it holds a credential.
        out.read = env.HYPERDRIVE.connectionString
          ? "connection string present (not shown)"
          : null;
      }
    } catch (error) {
      out.error = String(error);
    }
    return Response.json(out);
  },
};
