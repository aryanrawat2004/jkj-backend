# JKJ Assessment API

The Node.js API forwards signed-in requests to a Supabase Postgres function. Supabase checks verified identities, roster membership, and administrator access. It also enforces deadlines and stores answers.

## Run locally

1. In the specified, user-managed Supabase project, run [setup.sql](setup.sql) in the SQL Editor. It creates or updates the `jkj_private` schema, loads the 75 bilingual questions, and puts `admin@jkj.com` on the application’s administrator allowlist. Existing attempts and question changes are preserved when the script is rerun.
2. If you are setting up an empty project, import the employee codes and names from your private roster or add employees through the admin portal. If you already have a private `employee-roster.local.sql` import file, you can run it in the SQL Editor. Supabase Auth is used by administrators. If the admin uses an email sign-in link, allow `http://localhost:8082/admin` in Supabase Auth URL Configuration.
3. Copy `.env.example` to `.env` and set the project publishable key. Run `npm start` on Node.js 22 or later. The API listens on `127.0.0.1:8083` by default.
4. In the frontend's `.env.local`, set `VITE_JKJ_SUPABASE_URL`, `VITE_JKJ_SUPABASE_PUBLISHABLE_KEY`, and `VITE_JKJ_API_URL`. The API URL defaults to `http://localhost:8083`.

The admin signs in at `/admin` using an existing verified Supabase Auth account and adds employees by code and name. After the common exam code upgrade, employees sign in at `/` with their employee ID and the active common code. Employee sessions expire after 12 hours. The initial duration is 60 minutes and can be changed for future attempts. Each employee has one attempt. Removing a question preserves the question shown in existing attempts. The administrator can review responses once an attempt is submitted or expires.

For hosting, configure `HOST=0.0.0.0` and the HTTPS frontend origins in `FRONTEND_ORIGINS`. Set `VITE_JKJ_API_URL` to the public HTTPS API URL before building the frontend. Add the hosted frontend callback URLs to Supabase Auth if using email links.

## Verify Supabase setup

In Database → Tables, select `jkj_private` in the schema dropdown. Run [verify-setup.sql](verify-setup.sql) in the SQL Editor to see the table names, exact counts, and whether the administrator Auth user exists, is confirmed, and has a password configured.

The allowlist entry and the Auth account are separate. If `auth_account_exists` is false, create `admin@jkj.com` under Authentication → Users and set the account password there. If the account exists, verify its email and use the password established for that account or recover it through Supabase Auth.

## Desktop admin upgrade

For an existing database, run admin-workspace.sql to enable question editing, optional Hindi translations, and employee details on new records. If you have a private employee details SQL import, use it to backfill the roster in Supabase. The backend uses its existing employee details JSON fallback for joining dates that have yet to be backfilled.

## Common exam codes

Run [common-exam-code-upgrade.sql](common-exam-code-upgrade.sql) in the project's Supabase SQL Editor after the base setup and any older workspace upgrades. This enables Generate Code and switches employee sign-in to employee ID and a saved common code. If the dashboard reports that code setup is required, apply this script and refresh the page.

Run [exam-back-lock-upgrade.sql](exam-back-lock-upgrade.sql) next. It enables the browser Back interruption flow, retains saved answers without submitting, and lets admins restore access to the same attempt. If the common code upgrade is rerun, apply the Back lock upgrade again afterward.

Run [exam-code-history-upgrade.sql](exam-code-history-upgrade.sql) after the Back lock upgrade. Newly saved codes are stored in Supabase Vault and are visible from signed-in Admin Exam settings. Older versions stay masked. To store the existing active code, enter the same code and select Save Code.

Run [exam-question-solutions-upgrade.sql](exam-question-solutions-upgrade.sql) after the Back lock upgrade. It includes encrypted exam code history and enables correct options and explanations in the admin question bank. Employee exam responses continue to contain only the question and answer choices.

Run [exam-code-list-upgrade.sql](exam-code-list-upgrade.sql) after the question solutions upgrade to show all saved code versions in Exam settings, including entries outside the recent activity log.

If you reinstall an older setup script, reapply the common exam code, Back lock, question solutions, and exam code list upgrades in that order. Run `npm test` to verify the Node API and the local Postgres flow.

## Section B photo storage

Apply the complete [written-section-upgrade.sql](written-section-upgrade.sql) after the Back lock upgrade. It creates the private `jkj-written-answers` bucket and adds the Section B database functions. Apply the latest version if the written question bank is already installed.

Copy a secret key beginning with `sb_secret_` from the same Supabase project used by the assessment API. Set it as `SUPABASE_SECRET_KEY` in the backend's ignored `.env` and restart the local Node process. On Render, set the variable under the backend service's **Environment** and save and deploy. Keep the value on the backend. The frontend uses the publishable key.

In **Exam settings → Exam sections**, select **Recheck photo storage** if the page was open during setup. The switch becomes available when the API can reach the private bucket.
