# Affectra deploy check

Asks [Affectra](https://affectra.eu) whether a container image may be deployed, and fails the
job if every release that has the image is archived. Put it before the step that deploys.

```yaml
jobs:
  deploy:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      packages: read
    steps:
      # A private registry needs a login, to look up the tag.
      - uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ github.token }}
      - id: check
        uses: affectra/deploy-check@v1.0.0 # or pin the release's commit
        with:
          organization: acme
          api-key: ${{ secrets.AFFECTRA_API_KEY }}
          image: ghcr.io/acme/gateway:1.4.0
      - run: ./deploy.sh "ghcr.io/acme/gateway@$DIGEST"
        env:
          DIGEST: ${{ steps.check.outputs.digest }}
```

**Deploy the `digest` output, not the tag.** A tag can move after the check.

## Without a stored key

If your organization trusts the repository under **Trusted publishers** in Affectra, the job can use
GitHub's own token instead of `api-key`. Leave out `api-key` and give the job the permission:

```yaml
    permissions:
      contents: read
      id-token: write # lets the job prove to Affectra which repository it runs in
      packages: read
```

Trust lets a repository upload SBOMs and build provenance too, and what it signs counts as trusted
unless the trust is restricted to a GitHub environment. If a repository only deploys, restrict the
trust to its deploy workflow and environment. A read-only key can't upload, but it is a stored
secret that can read your whole organization. An own Affectra instance needs an API later than 0.1.47 for this.

## What to check

Give one of these:

| Input | |
|---|---|
| `image` | An image by tag or digest. A tag is looked up with `docker buildx`, which GitHub's runners have |
| `digest` | The image's digest, `sha256:...`, for example from the build job |
| `product`, `version`, optionally `variant` | The release's names, for images Affectra has no attestation for. The check is then about the release, not the image you deploy |

Affectra knows an image from a signed SBOM attestation or build provenance that names its digest
and that your organization trusted when it was uploaded. For a multi-platform image, check the
digest of its index: `image` with a tag does that.

## What happens

| Verdict | When | The step |
|---|---|---|
| `allow` | An active release has the image | passes |
| `deny` | Every release that has the image is archived | fails, always |
| `unknown` | No release has the image | fails; `on-unknown: warn` passes with a warning |
| no answer | Affectra can't be reached, is down or is rate limiting, after a few retries | fails; `on-error: warn` passes with a warning |

A rejected key or token, a wrong organization, a wrong input or a tag that doesn't exist always fails, also
with `warn`. To deploy an archived release after all, an admin unarchives it in Affectra.

## Other inputs

| Input | Default | |
|---|---|---|
| `organization` | | Required. Your organization's slug, as in its URLs |
| `api-key` | | An API key, from a secret; without it, the job's GitHub token is used. A read-only key is enough; a tool proxy's key works too and gets only the verdict |
| `url` | `https://api.affectra.eu` | The API address of your own Affectra instance, which needs API 0.1.47 or later |
| `audience` | `url` | The audience of the GitHub token. Set it only if your Affectra admin says so |
| `on-unknown` | `fail` | `fail` or `warn` |
| `on-error` | `fail` | `fail` or `warn` |

## Outputs

| Output | |
|---|---|
| `digest` | The digest that was checked. Empty if the step failed, or if the check was by product and version |
| `verdict` | `allow`, `deny` or `unknown`. Empty if there was no answer |

The check runs in your pipeline, so whoever can edit the workflow can remove it.

## Development

`test/run.sh` runs `check.sh` against a fake Affectra. It needs bash, curl, jq and python3.
