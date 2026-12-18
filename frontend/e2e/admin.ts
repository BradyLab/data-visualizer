// Helpers for the admin pages
import { expect, type Locator, type Page } from "@playwright/test";

/**
 * The User Management table row with this email. The table shows 10 users a page and a long run creates many users, so this pages
 * forward until the row shows up (a user invited while the page is open lands at the end). Each step waits for the footer's
 * "1-10 of 120" text to change, so a page is never skipped before it has rendered
 */
export const userRow = async (page: Page, email: string): Promise<Locator> => {
    const row = page.getByRole("row").filter({ hasText: email });
    const footer = page.locator(".v-data-table-footer__info");
    const next = page.getByRole("button", { name: "Next page" });
    await expect(async () => {
        for (;;) {
            if ((await row.count()) > 0) return;
            if (!(await next.isEnabled())) throw new Error(`${email} is not in the table yet`);
            const before = await footer.innerText();
            await next.click();
            await expect(footer).not.toHaveText(before);
        }
    }).toPass({ timeout: 20_000 });
    return row;
};

/**
 * Opens a Vuetify dropdown and picks the option with this exact text. Long lists (users and datasets, hundreds of rows after a long run)
 * only render the rows in view, so the list is scrolled until the option exists (a plain getByRole('option') would not find rows below
 * the fold). The lists are in creation order and tests pick the rows they have just created, so the end of the list is tried first
 */
export const pickOption = async (page: Page, field: Locator, name: string) => {
    await field.click();
    // The menu of the previous dropdown can still be fading out, so the list is the one this field controls (aria-controls), not the last
    // one in the page. The field is the role=combobox element itself (.v-field), or holds it (the whole .v-select)
    const menuId =
        (await field.getAttribute("aria-controls")) ??
        (await field.locator("[aria-controls]").first().getAttribute("aria-controls"));
    if (!menuId) throw new Error("The dropdown field does not say which menu it controls");
    const list = page.locator(`[id="${menuId}"]`).getByRole("listbox");
    const option = list.getByRole("option", { name, exact: true });
    await expect(list).toBeVisible();
    // The menu can still be sliding into place (or be re-rendered) when it first appears, and another field can sit under it for a moment,
    // so the hover is retried until the list is stable and on top
    await expect(async () => {
        await list.hover({ timeout: 2_000 });
    }).toPass({ timeout: 10_000 });

    const frame = () =>
        page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    const scrollToOption = async () => {
        // The list only estimates its height until its rows are rendered, so one jump to the end lands short of it and each further jump
        // lands closer. Done until the option shows up, the jumps stop getting anywhere, or there are enough of them
        let before = -1;
        for (let jump = 0; jump < 12 && (await option.count()) === 0; jump++) {
            const height = await list.evaluate((el) => {
                el.scrollTop = el.scrollHeight;
                return el.scrollHeight;
            });
            await frame();
            if (height === before && jump > 2) break;
            before = height;
        }
        // Not at the end (a row picked from an older run, a short multi-select list): scan down from the top. The rows render a frame after
        // a scroll, so a step is half the list's height, and the list can still be laying out on the first steps (nothing to scroll yet), so
        // its end is only trusted after several steps in a row
        let stuck = 0;
        for (let step = 0; (await option.count()) === 0 && stuck < 5 && step < 400; step++) {
            const moved = await list.evaluate((el, first) => {
                const previous = el.scrollTop;
                el.scrollTop = first ? 0 : el.scrollTop + Math.max(el.clientHeight / 2, 60);
                return el.scrollTop !== previous;
            }, step === 0);
            stuck = moved || step === 0 ? 0 : stuck + 1;
            await frame();
        }
    };

    // A multi-select menu stays open after a pick
    if ((await list.getAttribute("aria-multiselectable")) === "true") {
        await scrollToOption();
        await option.click();
        return;
    }
    // A single-select menu closes on a pick, and it must be closed so it cannot cover the next field (which may also be disabled until
    // this pick settles). The list can re-render under the click (e.g. the users change when a dataset is chosen), which swallows it or
    // scrolls the list back to the top, so the whole pick is repeated until the field shows the option
    const selected = field.locator(".v-select__selection-text");
    const isPicked = async () => (await selected.count()) > 0 && (await selected.first().innerText()).includes(name);
    // Picking by keyboard instead of by scrolling and clicking: on a list of a hundred rows or more (WebKit most of all) the virtualized list
    // keeps re-rendering its rows while Playwright scrolls to and clicks one, so the click finds the option detached, not stable or gone.
    // The End key makes Vuetify focus the last row and scroll the list there itself; the rows a test has just created are at the end.
    // (Typing the name does not work: titles that share a long prefix, such as datasets created a second apart, make Vuetify's lookup pick
    // a neighbour.) The key goes to the focused element, and WebKit does not always focus the input when its field is clicked: focus it first
    const jumpToEnd = async () => {
        await field
            .locator("input")
            .first()
            .focus({ timeout: 2_000 })
            .catch(() => {});
        await page.keyboard.press("End");
    };
    const pickByKeyboard = async () => {
        await jumpToEnd();
        for (let press = 0, waited = 0; press < 60 && waited < 40;) {
            // The title of the row that has the focus, or null while the focus is not on a row (it lands a moment after the key press)
            const active = await page.evaluate(() => {
                const row = document.activeElement;
                if (row?.getAttribute("role") !== "option") return null;
                return (row.querySelector(".v-list-item-title") ?? row).textContent?.trim() ?? "";
            });
            if (active === name) {
                await page.keyboard.press("Enter");
                return true;
            }
            if (active === null) {
                waited++;
                await frame();
            } else {
                press++;
                await page.keyboard.press("ArrowUp");
            }
        }
        return false;
    };
    let tried = false;
    await expect(async () => {
        // A try that picked the option but then failed to see the menu close: only the closing is left (not on the first try, when the
        // field may already show this value and the menu still has to be used)
        if (tried && (await isPicked())) {
            await expect(list).toBeHidden({ timeout: 2_000 });
            return;
        }
        tried = true;
        // An earlier try can have closed the menu without the right option picked: open it again
        if (!(await list.isVisible())) {
            await field.click();
            await expect(list).toBeVisible({ timeout: 2_000 });
        }
        // Walk up from the end of the list to the option and pick it with Enter (a few presses, as it is among the last rows). If it is not
        // found, or the focus never reached the list, the scrolling and click pick it as before
        if (!(await pickByKeyboard())) {
            if (await list.isVisible()) {
                await scrollToOption();
                await option.click({ timeout: 3_000 });
            }
        }
        await expect(list).toBeHidden({ timeout: 2_000 });
        await expect(async () => expect(await isPicked()).toBe(true)).toPass({ timeout: 2_000 });
    }).toPass({ timeout: 20_000 });
};
