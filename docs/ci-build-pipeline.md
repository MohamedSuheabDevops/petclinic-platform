# CI Build Pipeline

**Last Updated:** 2026-12-15
**Purpose:** How `build-push.yml` in the application repo builds, scans and pushes ARM64 images, and how to review Trivy results and allowlist a CVE (PETPLAT-49, PETPLAT-105, PETPLAT-53).

## Table of Contents

1. [Where the files live](#where-the-files-live)
2. [Pipeline flow](#pipeline-flow)
3. [Required secrets](#required-secrets)
4. [Procedure: review Trivy results](#procedure-review-trivy-results)
5. [Procedure: allowlist an accepted CVE](#procedure-allowlist-an-accepted-cve)
6. [Design notes and limits](#design-notes-and-limits)

## Where the files live

The build runs in the **application repo fork** (the OIDC trust policy is scoped to it, see [github-oidc-setup.md](./github-oidc-setup.md)). The platform repo only contains the tag-update half.

| File (application repo) | Purpose |
|---|---|
| `.github/workflows/build-push.yml` | Trigger, change detection, build matrix, scan, push, dispatch |
| `.github/actions/aws-ecr-login/action.yml` | Reusable: OIDC role assumption + ECR login |
| `.github/actions/trivy-scan/action.yml` | Reusable: report, HIGH warning, CRITICAL gate |
| `.github/trivy/.trivyignore` | CVE allowlist |

The reusable pieces are composite actions, not reusable workflows: GitHub only loads reusable workflows from `.github/workflows/` itself (not a `reusable/` subfolder), and steps that must share one job's AWS credentials cannot be split into separate workflows.

## Pipeline flow

```
push to main
 -> changes   dorny/paths-filter, one filter per service folder -> JSON list of changed services
 -> build     matrix = changed services only, per service:
                mvnw package (jar) -> docker buildx build --platform linux/arm64 (QEMU)
                -> Trivy scan of the saved image (CRITICAL fails, HIGH warns) -> docker push
 -> notify    only if every build succeeded: repository_dispatch app-image-built
                {sha: 7 chars, services: "changed services"} -> platform repo update-image-tags.yml
```

- Image: `{account}.dkr.ecr.eu-central-1.amazonaws.com/petclinic-dev/{service}:{sha7}`, never `latest`.
- Auth: `aws-actions/configure-aws-credentials` with `role-to-assume` (OIDC); no access keys exist.
- The push step runs after the scan step, so a failed scan means nothing reaches ECR.
- Tests are not run here (`-DskipTests`); `maven-build.yml` runs them.

## Required secrets

Set in the application repo (Settings, Secrets and variables, Actions):

| Secret | Value |
|---|---|
| `AWS_ROLE_ARN` | `terraform output -raw github_actions_role_arn` (dev environment) |
| `AWS_REGION` | `eu-central-1` |
| `PLATFORM_REPO_TOKEN` | Fine-grained PAT, Contents: Read and write on `petclinic-platform` (created manually) |

## Procedure: review Trivy results

**When:** A build fails at "Gate on CRITICAL vulnerabilities", or you want to see HIGH warnings.
**Who:** Any engineer with Actions access.
**Time:** 10 minutes.

**Steps:**
1. Open the failed run in the application repo's Actions tab. The failing step prints a table of CRITICAL findings with package, installed and fixed versions.
2. Download the artifact `trivy-{service}` (JSON, HIGH and CRITICAL, after the allowlist). Retained 30 days.
3. List CRITICAL findings locally:
   ```bash
   jq -r '.Results[]?.Vulnerabilities[]? | select(.Severity=="CRITICAL") | [.VulnerabilityID,.PkgName,.InstalledVersion,.FixedVersion] | @tsv' trivy-{service}.json
   ```
4. Fix it: bump the dependency or base image (`eclipse-temurin:17` in `docker/Dockerfile`) to the fixed version, or accept the risk (next procedure).

**Verify:** A re-run passes the gate. HIGH findings appear as annotations on the run ("Trivy HIGH findings in {service}") but never block.

## Procedure: allowlist an accepted CVE

**When:** A CRITICAL finding is not exploitable here or has no fix yet, and the team accepts the risk.
**Who:** Team lead approves; any engineer edits via pull request.
**Time:** 10 minutes.

**Steps:**
1. Add one line to `.github/trivy/.trivyignore` with a reason, owner and an expiry so it gets re-reviewed:
   ```
   CVE-2024-12345 exp:2027-03-31   # not reachable: build-time only (owner: platform team)
   ```
2. Open a PR; the reviewer confirms the reason.

**Verify:** The next run no longer fails on that CVE until the expiry date passes.

**Rollback:** Delete the line; the gate applies again.

## Design notes and limits

- **Change detection is folder-based.** A change only to the root `pom.xml` or `docker/Dockerfile` does not rebuild anything, even though it affects all services. Touch each service folder, or extend the filters, when changing shared files.
- **One failed service blocks the dispatch** for the whole run (all-or-nothing), though services that finished before the failure are already in ECR.
- **Only `petclinic-dev` repos** are pushed. Prod promotion will need either a second push target or an ECR replication/retag step.
- **Not run on GitHub yet.** The workflow passed `actionlint`, and its build step was tried locally; the AWS, Trivy-action and dispatch steps have not executed against real services.
