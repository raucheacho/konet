import { describe, expect, it } from "vitest";
import { KonetRequestError } from "../index.js";

describe("exports", () => {
  it("re-exports KonetRequestError as a value, so instanceof works", () => {
    const error: unknown = new KonetRequestError("floor_held", "alice");
    expect(error instanceof KonetRequestError).toBe(true);
    expect((error as KonetRequestError).holder).toBe("alice");
  });
});
