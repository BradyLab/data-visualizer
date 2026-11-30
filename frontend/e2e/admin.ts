// Helpers for the admin pages
import { expect, type Locator, type Page } from '@playwright/test'

/**
 * The User Management table row with this email. The table shows 10 users a page and a long run creates many users, so this pages
 * forward until the row shows up (a user invited while the page is open lands at the end). Each step waits for the footer's
 * "1-10 of 120" text to change, so a page is never skipped before it has rendered
 */
export const userRow = async (page: Page, email: string): Promise<Locator> => {
  const row = page.getByRole('row').filter({ hasText: email })
  const footer = page.locator('.v-data-table-footer__info')
  const next = page.getByRole('button', { name: 'Next page' })
  await expect(async () => {
    for (;;) {
      if ((await row.count()) > 0) return
      if (!(await next.isEnabled())) throw new Error(`${email} is not in the table yet`)
      const before = await footer.innerText()
      await next.click()
      await expect(footer).not.toHaveText(before)
    }
  }).toPass({ timeout: 20_000 })
  return row
}

/**
 * Opens a Vuetify dropdown and picks the option with this exact text. Long lists only render the rows in view, so this scrolls the list
 * until the option exists (a plain getByRole('option') would not find rows below the fold)
 */
export const pickOption = async (page: Page, field: Locator, name: string) => {
  await field.click()
  const option = page.getByRole('option', { name, exact: true })
  // The menu of the previous dropdown can still be fading out, and the newest one is last in the page
  const list = page.getByRole('listbox').last()
  await expect(list).toBeVisible()
  // Scroll the list until the option is rendered or the end of the list is reached. The scroll position is set directly because mouse
  // wheel events are unreliable (smooth scrolling) in headless Firefox. A frame is awaited after each step so the list can render its new rows
  await expect(async () => {
    await list.hover({ timeout: 2_000 })
  }).toPass({ timeout: 10_000 })
  for (let step = 0; step < 300 && (await option.count()) === 0; step++) {
    const atEnd = await list.evaluate((el) => {
      const before = el.scrollTop
      el.scrollTop += 300
      return el.scrollTop === before
    })
    await page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))))
    if (atEnd && (await option.count()) === 0) break
  }
  // A multi-select menu stays open after a pick, so only a single-select one is expected to close
  const multiple = (await list.getAttribute('aria-multiselectable')) === 'true'
  await option.click()
  // Wait for the menu to close so it cannot cover the next field (which may also still be disabled until this pick settles)
  if (!multiple) await expect(list).toBeHidden()
}
