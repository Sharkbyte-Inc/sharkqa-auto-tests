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

If your previews keep one address per branch, keep the `concurrency` block below: it stops the job of an older commit, whose tests would otherwise be looking at the newer commit's preview. SharkQA does not pass a commit whose preview was replaced while it was being checked.

Set PREVIEW_ENV to the name your deployment provider reports to GitHub. The workflow waits up to ten minutes for a successful deployment of this exact PR head, and does not use one whose address was given to another commit after that. It looks at the newest 100 deployments of that name, so to run an older commit again, deploy it again first. With `preview_environment` the action asks GitHub again before it starts and before it reports, and does not pass a commit whose preview was replaced or marked inactive meanwhile.

A deployment that GitHub marked inactive is not used. When a deployment succeeds, GitHub does that by itself to earlier ones with the same environment name, also another pull request's, unless they are transient or were made with `auto_inactive: false`. If previews keep disappearing that way, use one of those, or an environment name for each pull request.

~~~yaml
name: SharkQA Auto Tests
on:
  pull_request:
    types: [opened, synchronize, reopened, closed]
concurrency:
  group: sharkqa-pr-${{ github.event.pull_request.number }}
  cancel-in-progress: true
permissions:
  pull-requests: write
  contents: read
  deployments: read
env:
  PREVIEW_ENV: Preview
jobs:
  verify:
    runs-on: ubuntu-latest
    steps:
      - name: Wait for the preview of this commit
        id: preview
        if: github.event.action != 'closed'
        env:
          GH_TOKEN: ${{ github.token }}
          SHA: ${{ github.event.pull_request.head.sha }}
          REPO: ${{ github.event.repository.name }}
        run: |
          # Every address shows the commit that was last deployed there, also if an older
          # deployment finished later. Only an address that shows this commit is used.
          for attempt in {1..60}; do
            found=$(gh api graphql -f owner="$GITHUB_REPOSITORY_OWNER" -f repo="$REPO" -f env="$PREVIEW_ENV" -f query='
              query($owner: String!, $repo: String!, $env: String!) {
                repository(owner: $owner, name: $repo) {
                  deployments(environments: [$env], first: 100, orderBy: {field: CREATED_AT, direction: DESC}) {
                    nodes { commitOid statuses(first: 100) { nodes { state environmentUrl createdAt } } }
                  }
                }
              }' --jq '
              def place: sub("/+$"; "") | (capture("^(?<scheme>[^:]+)://(?<host>[^/?#]+)(?<rest>.*)$")
                | (.scheme | ascii_downcase) + "://" + (.host | ascii_downcase | sub("[.]+:"; ":") | sub(":0*(?<port>[0-9]*)$"; ":" + .port) | sub(":(443)?$"; "") | sub("[.]+$"; "")) + .rest) // .;
              [.data.repository.deployments.nodes[] | .commitOid as $sha | .statuses.nodes as $all
                | ([$all[] | select(.state == "INACTIVE" or .state == "ERROR" or .state == "FAILURE") | .createdAt] | max // "") as $ended
                | $all[] | select(.state == "SUCCESS" and .environmentUrl != null)
                | {sha: $sha, url: .environmentUrl, at: .createdAt, up: (.createdAt > $ended)}] as $shown
              | [$shown[] | select(.sha == env.SHA)] as $mine
              | ([$mine[] | select(.up)] | max_by(.at)) as $ours
              | if ($mine | length) == 0 then "It has no successful deployment in this environment yet."
                elif $ours == null then "Its deployment is no longer active."
                elif all($shown[]; (.sha == $ours.sha and .up) or (.url | place) != ($ours.url | place) or .at < $ours.at) then $ours.url
                else "Another deployment has taken its address." end') || found="GitHub could not be asked."
            if [[ "$found" =~ ^https://[^[:space:]]+$ ]]; then echo "url=$found" >> "$GITHUB_OUTPUT"; exit 0; fi
            sleep 10
          done
          echo "No preview shows $SHA. $found" >&2
          exit 1
      - uses: Sharkbyte-Inc/sharkqa-auto-tests@v1
        id: qa
        with:
          api_url: https://app.sharkqa.com
          api_token: ${{ secrets.SHARKQA_API_TOKEN }}
          project: your-project-id
          preview_url: ${{ steps.preview.outputs.url }}
          preview_environment: ${{ env.PREVIEW_ENV }}
      - if: steps.qa.outputs.status == 'cancelled'
        run: exit 1
~~~

See `action.yml` for the other inputs.

Each `environment_id` and `base_environment_id` pair keeps its own comment. If several jobs check different previews with the same environment, give each a `comment_name`, or they replace each other's comment.

A pull request's checks may create records on the preview to prove a claim, for example a test to open, and run the same steps on `base_environment_id`. Point that at a preview of your base branch, not at production.

Include `closed`. A check kept from a pull request proves a change that isn't on the base branch yet, so it only guards other pull requests once SharkQA hears that its pull request merged. Closed without merging, its checks are removed. On `closed` the action only reports this and starts no run.

## Tests

`bash test.sh` runs the script against stand-ins for `curl` and `gh`. It needs `jq`.

## Licence

MIT. See [LICENSE](LICENSE).
