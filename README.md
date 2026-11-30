# Monthly Product Target & Zone Submission

A GitHub Pages frontend backed by Supabase. Product Name, Product Picture mapping and Product ID are bundled in the local `products.json` catalogue snapshot. **The deployed website has no Google Sheets connection and reads no data from Google Sheets. Stock values are entered manually by Admin through Excel import.**

## Monthly workflow

1. Admin imports the stock workbook. Import mode is **Replace**: the workbook becomes the new opening-stock snapshot. Finalized targets for the month being imported are preserved; reservations from previous months remain in the historical reports but do not consume the new month’s stock. An import below this month’s already-finalized target is rejected. Products omitted from the workbook retain only this month’s already-reserved value (so available stock is zero).
2. Each Zonal Head selects their assigned zone, enters the target amount (BDT) against each product and presses **Review target**.
3. The app opens a separate second-review page showing the full product list, each amount, zone, month, line count and grand total.
4. Only after **Confirm final submission** does the database atomically finalize the target and reserve stock. A zone may submit only once per month. Concurrent attempts are protected by the unique month/zone constraint and row-level stock locks.
5. After successful finalization, the Zonal Head's browser automatically downloads an Excel file containing product name, product ID, target value and total.
6. Admin dashboard shows which zones submitted, who submitted, submission time, total target and line count. Admin can open a zone to inspect product-wise values and export that zone's Excel.

## Setup

1. Create a Supabase project.
2. Run `supabase/schema.sql` in the Supabase SQL Editor.
3. In Supabase Authentication, create one account per Admin and Zonal Head.
4. Add a matching row in `public.profiles` for each Auth user. Example SQL is at the bottom of `schema.sql`. Set `active=true`, `role='admin'` for Admin; set `role='zonal_head'` and the exact zone for each Zonal Head.
5. Update `config.js` with Supabase project URL, anon key and the five exact zone names.
6. Publish the product catalogue Google Sheet as viewable by the web app, or replace `loadCatalog()` in `app.js` with the one-time embedded product master JSON. The sheet is used only for product identity/name/image; it is not a stock source.
7. Push the contents of this folder to a GitHub repository and enable GitHub Pages.

## Stock Excel format

The first worksheet must have these headers:

| Product ID | Stock Value |
|---|---:|
| 500049 | 50000 |

The downloadable template uses `product_id` and `stock_value`. Keep one row per Product ID. The Replace import validates the entire workbook before changing anything.

## Security notes

- Never put the Supabase `service_role` key in GitHub Pages. Use only the anon/public key.
- Only Admin profiles can replace stock and view the all-zone dashboard.
- A Zonal Head can only finalize for the zone assigned to their profile.
- Final submissions cannot be edited by Zonal Heads. Any correction workflow should be implemented as an explicit Admin-controlled adjustment/audit feature, not by editing finalized rows.
- This is a deployable starter project, not live-connected until Supabase is configured, profiles are created, zone names are finalized, and the product catalogue is made accessible or embedded.


## Product images and offline behaviour

Each product record in `products.json` contains its product name, product ID and the matching product image address captured from the catalogue. The Google Sheet is not queried by the website. The image files themselves are still served by the original product-image host; therefore an internet connection is needed to display them. If fully offline/local image files are required, the image host must allow the 331 image files to be downloaded and redistributed, or the files must be supplied separately.
