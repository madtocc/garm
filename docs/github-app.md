# Create the GitHub App GARM uses

GARM talks to GitHub as a GitHub App installed on the organisation. The App only
needs permission to manage self-hosted runners; it never reads code.

## 1. Create the App

1. Open the org: `https://github.com/organizations/<ORG>/settings/apps` and click
   **New GitHub App**.
2. **GitHub App name**: something like `<org>-garm-runners`. The name is global
   on GitHub, so add a suffix if it is taken.
3. **Homepage URL**: any URL, for example the org's GitHub page.
4. **Webhook**: untick **Active**. Scale sets long-poll GitHub, so no webhook is
   needed and GARM never has to be reachable from the internet.
5. **Permissions**. Set exactly these and leave everything else at *No access*:

   | Section      | Permission            | Access         | Why                                  |
   |--------------|-----------------------|----------------|--------------------------------------|
   | Repository   | Metadata              | Read-only      | Mandatory for every App              |
   | Organization | Self-hosted runners   | Read and write | Create scale sets and JIT runners    |

   Repository *Administration* and *Webhooks* are **not** needed for org-level
   scale sets. GARM's own docs list them for repo-level pools with webhooks.
6. **Where can this GitHub App be installed?**: *Only on this account*.
7. Click **Create GitHub App**.

## 2. Note the App ID and generate the private key

On the App's **General** page:

- **App ID** is shown near the top. This is `GARM_GITHUB_APP_ID`.
- Under **Private keys**, click **Generate a private key**. A `.pem` file
  downloads. Move it into this repository as `secrets/github-app.pem`
  (the `secrets/` directory is gitignored, mode 700) and make it private:

  ```sh
  mv ~/Downloads/<org>-garm-runners.*.private-key.pem secrets/github-app.pem
  chmod 600 secrets/github-app.pem
  ```

  GARM stores the key encrypted in its database once `scripts/bootstrap.sh`
  has run, but keep the file: `scripts/teardown.sh` and re-bootstraps need it.

## 3. Install the App on the organisation

1. On the App page, **Install App** in the left menu, then **Install** next to
   the org.
2. Choose **All repositories**. Access to repository contents is not granted by
   this (the App has no contents permission); it only lets runners serve every
   repository the org's runner policy allows (see [security.md](security.md)).
3. After installing, the browser lands on
   `https://github.com/organizations/<ORG>/settings/installations/<NUMBER>`.
   That number is the **Installation ID**, `GARM_GITHUB_APP_INSTALLATION_ID`.
   It is also visible later under org **Settings > GitHub Apps > Configure**.

## 4. Fill in `.env`

```dotenv
GARM_GITHUB_APP_ID=123456
GARM_GITHUB_APP_INSTALLATION_ID=78901234
GARM_GITHUB_APP_PRIVATE_KEY_PATH=./secrets/github-app.pem
GARM_GITHUB_ORG=<ORG>
GARM_GITHUB_REPO=
```

Then run `scripts/bootstrap.sh`. It adds the credentials to GARM as
`github` (auth type `app`), registers the org and creates the scale set.

## Rotating or revoking

- **New key**: generate a second private key on the App page, replace
  `secrets/github-app.pem`, copy it into the container
  (`docker compose cp secrets/github-app.pem garm:/tmp/k.pem`), run
  `scripts/garm-cli github credentials update <id> --private-key-path /tmp/k.pem`
  (`<id>` from `scripts/garm-cli github credentials list`), remove the copy
  with `docker compose exec garm rm /tmp/k.pem`, and delete the old key on
  GitHub.
- **Revoke everything**: uninstall the App from the org. Running runners finish
  their job; GARM can no longer create new ones.
