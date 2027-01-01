import { DurableObject } from "cloudflare:workers";

// A stand-in for an internal service: a Worker with no public URL.
export default {
  async fetch() {
    return new Response("canary: read from a Worker with no public URL");
  },
};

// A Durable Object class that belongs to this Worker.
export class Canary extends DurableObject {
  async fetch() {
    return new Response("canary: answered by another Worker's Durable Object");
  }
}
