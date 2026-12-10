// Turns the Markdown of an editable page into safe HTML. Admins write the text, but everyone sees the result, so it is always sanitized
import { Marked } from "marked";
import DOMPurify from "dompurify";

// The page supplies its own h1 ("ABOUT"), so a "#" in the text becomes an h2, "##" an h3, and so on (h6 at most);
// that keeps one h1 per page and no skipped heading levels
const marked = new Marked({
    gfm: true,
    renderer: {
        heading({ tokens, depth }) {
            const level = Math.min(depth + 1, 6);
            return `<h${level}>${this.parser.parseInline(tokens)}</h${level}>\n`;
        },
    },
});

/** The Markdown as sanitized HTML: scripts, event handlers, inline styles and form controls are removed */
export function renderMarkdown(source: string): string {
    const html = marked.parse(source, { async: false });
    return DOMPurify.sanitize(html, {
        FORBID_ATTR: ["style"],
        FORBID_TAGS: ["style", "form", "input", "button", "textarea", "select"],
    });
}

// Dataset descriptions allow inline formatting (bold, italics, strikethrough, code, links, and underline written as <u>text</u>,
// since Markdown has no underline), lists, and paragraphs/line breaks.
// Headings are shown as plain paragraphs and images are dropped; any other tag (tables, raw HTML) is reduced to its text
const descriptionMarked = new Marked({
    gfm: true,
    breaks: true,
    renderer: {
        heading({ tokens }) {
            return `<p>${this.parser.parseInline(tokens)}</p>\n`;
        },
        image() {
            return "";
        },
    },
});

/** A dataset description as sanitized HTML with inline formatting and lists, but no headings or images. `links: false` keeps the link text without the link (for use inside a link) */
export function renderDescription(source: string, { links = true }: { links?: boolean } = {}): string {
    const html = descriptionMarked.parse(source, { async: false });
    return DOMPurify.sanitize(html, {
        ALLOWED_TAGS: ["p", "br", "strong", "b", "em", "i", "del", "s", "code", "u", "ul", "ol", "li", ...(links ? ["a"] : [])],
        ALLOWED_ATTR: links ? ["href", "title"] : [],
    });
}
