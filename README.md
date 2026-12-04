# JKJ Assessment API

The Node.js API forwards signed-in requests to a Supabase Postgres function. Supabase checks verified identities, roster membership, and administrator access. It also enforces deadlines and stores answers.

## Run locally

1. In the specified, user-managed Supabase project, run [setup.sql](setup.sql) in the SQL Editor. It creates or updates the `jkj_private` schema, loads the 75 bilingual questions, and puts `admin@jkj.com` on the application’s administrator allowlist. Existing attempts and question changes are preserved when the script is rerun.
2. Run the local `employee-roster.local.sql` file in the same SQL Editor to import the staff list's employee codes and names. Supabase Auth email or password is only used by administrators. If the admin uses an email sign-in link, allow `http://localhost:8082/admin` in Supabase Auth URL Configuration.
3. Copy `.env.example` to `.env` and set the project publishable key. Run `npm start` on Node.js 22 or later. The API listens on `127.0.0.1:8083` by default.
4. In the frontend's `.env.local`, set `VITE_JKJ_SUPABASE_URL`, `VITE_JKJ_SUPABASE_PUBLISHABLE_KEY`, and `VITE_JKJ_API_URL`. The API URL defaults to `http://localhost:8083`.

The admin signs in at `/admin` using an existing verified Supabase Auth account and adds employees by code and name. An employee signs in at `/` with those two fields. Name matching ignores letter case and repeated spaces. Employee sessions expire after 12 hours. The initial duration is 60 minutes and can be changed for future attempts. Each employee has one attempt. Removing a question preserves the question shown in existing attempts. The administrator can review responses once an attempt is submitted or expires.

For hosting, configure `HOST=0.0.0.0` and the HTTPS frontend origins in `FRONTEND_ORIGINS`. Set `VITE_JKJ_API_URL` to the public HTTPS API URL before building the frontend. Add the hosted frontend callback URLs to Supabase Auth if using email links.

## Verify Supabase setup

In Database → Tables, select `jkj_private` in the schema dropdown. Run [verify-setup.sql](verify-setup.sql) in the SQL Editor to see the table names, exact counts, and whether the administrator Auth user exists, is confirmed, and has a password configured.

The allowlist entry and the Auth account are separate. If `auth_account_exists` is false, create `admin@jkj.com` under Authentication → Users and set the account password there. If the account exists, verify its email and use the password established for that account or recover it through Supabase Auth.

## Desktop admin upgrade

For an existing database, run admin-workspace.sql to enable question editing, optional Hindi translations, and employee details on new records. Run employee-details.local.sql to backfill department and joining date for the existing roster. Keep the local employee-details files private. The local API can also show the workbook values before the backfill.

## Common exam codes

Run [common-exam-code-upgrade.sql](common-exam-code-upgrade.sql) in the project's Supabase SQL Editor after the base setup and any older workspace upgrades. This enables Generate Code and switches employee sign-in to employee ID and a saved common code. If the dashboard reports that code setup is required, apply this script and refresh the page.

Run [exam-back-lock-upgrade.sql](exam-back-lock-upgrade.sql) next. It enables the browser Back interruption flow, retains saved answers without submitting, and lets admins restore access to the same attempt. If the common code upgrade is rerun, apply the Back lock upgrade again afterward.

Apply the common exam code upgrade last if you rerun setup.sql or admin-workspace.sql, since both define older RPC versions. Run `npm test` to verify the Node API and the local Postgres flow.
