# SharkQA Auto Tests action

Sends a pull request and its preview deployment to SharkQA, waits for the result, and reports it on the pull request.

## Setup

1. In SharkQA, give the environment a `BASE_URL` variable and a test account, one variable ending in `EMAIL`, `USERNAME`, `USER` or `LOGIN`, and an encrypted one ending in `PASSWORD`, `PASS` or `PWD`.
2. **Allow your preview hosts.** A preview gets the environment's test account, headers and cookies, so SharkQA only accepts a preview whose host is the host of `BASE_URL`, or matches the environment's `PREVIEW_HOSTS` variable. Otherwise the request fails with a 422 that names the variable.

   `PREVIEW_HOSTS` is a comma separated list, for example `pr-*.preview.example.com,staging.example.com`.

   - `*` matches within one DNS label, and only in the first label.
   - A pattern that hands out a whole namespace is ignored: `*`, `*.laravel.cloud`, `*x.com`, `foo.*.example.com`. Anyone can get a host under those, and would then receive the account.
   - On a shared platform such as `laravel.cloud`, `vercel.app` or `netlify.app`, other customers can also register hosts that match a pattern like `myapp-*.laravel.cloud`. Prefer a domain you own for previews. If you must use such a pattern, use a test account with nothing of value in it, and keep the API token secret, since whoever holds it can name the preview.
   - The preview has to use https and the same port as `BASE_URL`.
   - The base environment, if you give one, has to list its own host in its `PREVIEW_HOSTS`. A pull request's checks may create data there, so it must be a preview, never production.
3. Create a SharkQA API token with the `auto-tests:run` and `runs:read` abilities, and store it as a repository secret.

## Usage

```yaml
on:
  pull_request:
    types: [opened, synchronize, reopened, closed]

permissions:
  contents: read
  pull-requests: write

jobs:
  auto-tests:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: Sharkbyte-Inc/sharkqa-auto-tests@v1
        with:
          api_url: https://app.sharkqa.com
          api_token: ${{ secrets.SHARKQA_API_TOKEN }}
          project: your-project-id
          preview_url: https://myapp-pr-${{ github.event.number }}.laravel.cloud
```

See `action.yml` for the other inputs.

A pull request's checks may create records on the preview to prove a claim, for example a test to open, and run the same steps on `base_environment_id`. Point that at a preview of your base branch, not at production.

Include `closed`. A check kept from a pull request proves a change that isn't on the base branch yet, so it only guards other pull requests once SharkQA hears that its pull request merged. Closed without merging, its checks are removed. On `closed` the action only reports this and starts no run.

## Tests

`bash test.sh` runs the script against stand-ins for `curl` and `gh`. It needs `jq`.

## Licence

MIT. See [LICENSE](LICENSE).
