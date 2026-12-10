import { describe, expect, it } from "vitest";
import { renderDescription } from "@src/utils/markdown";

describe("renderDescription", () => {
    it("keeps inline formatting and links", () => {
        const html = renderDescription("**b** *i* `c` [x](https://example.org)");
        expect(html).toContain("<strong>b</strong>");
        expect(html).toContain("<em>i</em>");
        expect(html).toContain("<code>c</code>");
        expect(html).toContain('<a href="https://example.org">x</a>');
    });
    it("keeps lists and underline", () => {
        const html = renderDescription("- a\n- b\n\n1. c\n\n<u>under</u>");
        expect(html).toContain("<ul>");
        expect(html).toContain("<ol>");
        expect(html).toContain("<li>a</li>");
        expect(html).toContain("<u>under</u>");
    });
    it("shows headings as plain paragraphs", () => {
        const html = renderDescription("# Title\n\ntext");
        expect(html).not.toMatch(/<h\d/);
        expect(html).toContain("<p>Title</p>");
    });
    it("drops images, scripts and raw HTML tags", () => {
        const html = renderDescription("![alt](https://e.org/a.png) <img src=x onerror=alert(1)><script>alert(1)</script>");
        expect(html).not.toMatch(/<img|<script|onerror/);
    });
    it("can drop links but keep their text", () => {
        const html = renderDescription("[x](https://example.org)", { links: false });
        expect(html).not.toContain("<a");
        expect(html).toContain("x");
    });
});
