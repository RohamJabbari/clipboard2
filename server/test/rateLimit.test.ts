import { describe, expect, it } from "vitest";
import { RateLimiter } from "../src/rateLimit.js";

/** Runs syncs of `size` requests that start over when one is refused; returns how many tries one took. */
function syncsUntilDone(limiter: RateLimiter, size: number, maxTries: number): number | null {
  let now = 0;
  for (let i = 0; i < 120; i++) limiter.take("mac", now); // a burst used everything up
  for (let attempt = 1; attempt <= maxTries; attempt++) {
    let wait = 0;
    for (let i = 0; i < size && wait === 0; i++) wait = limiter.take("mac", now);
    if (wait === 0) return attempt;
    now += wait * 1000;
  }
  return null;
}

describe("RateLimiter", () => {
  it("asks for the time one token takes by default", () => {
    const limiter = new RateLimiter(60);
    for (let i = 0; i < 60; i++) expect(limiter.take("a", 0)).toBe(0);
    expect(limiter.take("a", 0)).toBe(1);
    expect(limiter.take("b", 0)).toBe(0);
  });

  it("lets a refused sync finish after the wait it was told", () => {
    expect(syncsUntilDone(new RateLimiter(120), 8, 1000)).toBeNull(); // the loop this prevents
    expect(syncsUntilDone(new RateLimiter(120, 60), 8, 1000)).toBe(2);
    expect(syncsUntilDone(new RateLimiter(120, 60), 60, 1000)).toBe(2);
  });

  it("never asks for more than a full bucket", () => {
    const limiter = new RateLimiter(2, 50);
    limiter.take("a", 0);
    limiter.take("a", 0);
    expect(limiter.take("a", 0)).toBe(60);
  });
});
