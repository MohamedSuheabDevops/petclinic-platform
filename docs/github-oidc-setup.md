# GitHub Actions OIDC and Image Tag Mechanism

**Last Updated:** 2026-12-15
**Purpose:** How CI authenticates to AWS without long-lived keys (PETPLAT-52) and how a new image tag reaches `helm-values/` and ArgoCD (PETPLAT-50, PETPLAT-87).

## Table of Contents

1. [What gets created](#what-gets-created)
2. [Trust policy](#trust-policy)
3. [Procedure: configure OIDC federation](#procedure-configure-oidc-federation)
4. [Procedure: dispatch from the application repo](#procedure-dispatch-from-the-application-repo)
5. [Image tag update mechanism](#image-tag-update-mechanism)
6. [Security notes](#security-notes)

## What gets created

Module `terraform/modules/github-oidc/`, instantiated once in `terraform/environments/dev` (the OIDC provider is account-wide):

| Resource | Name |
|---|---|
| IAM OIDC provider | `token.actions.githubusercontent.com` (audience `sts.amazonaws.com`) |
| IAM role | `petclinic-github-actions-role` |
| Inline policy | `petclinic-github-actions-role-ecr-push` |

Permissions are ECR push only: `ecr:GetAuthorizationToken` (resource `*`, AWS offers no resource-level scoping for it) and `ecr:BatchCheckLayerAvailability`, `ecr:InitiateLayerUpload`, `ecr:UploadLayerPart`, `ecr:CompleteLayerUpload`, `ecr:PutImage` on `petclinic-dev/*` and `petclinic-prod/*` repositories only. No pull, no S3, no DynamoDB, no Terraform access.

## Trust policy

| Condition | Value |
|---|---|
| Action | `sts:AssumeRoleWithWebIdentity` |
| Principal | the GitHub OIDC provider |
| `token.actions.githubusercontent.com:aud` | `sts.amazonaws.com` |
| `token.actions.githubusercontent.com:sub` (StringEquals) | `repo:MohamedSuheabDevops/spring-petclinic-microservices:ref:refs/heads/main` |

The subject points at the **application repo** because the build workflow runs there, not in the platform repo. The username was taken from the app repo's remote (`git -C ../spring-petclinic-microservices remote get-url origin`). Pull-request builds, other branches and other repos cannot assume the role. If the app repo moves or you fork under another account, change `github_username` in the dev environment.

## Procedure: configure OIDC federation

**When:** First-time CI setup, or after the account is recreated.
**Who:** Cloud engineer with Terraform access to the dev environment.
**Time:** 10 minutes.

**Steps:**
1. Plan and apply (always from a saved plan):
   ```bash
   cd terraform/environments/dev
   terraform plan -out plan.out
   terraform apply plan.out
   ```
2. Read the role ARN:
   ```bash
   terraform output -raw github_actions_role_arn
   ```
3. In the application repo (GitHub: Settings, Secrets and variables, Actions) add:

   | Secret | Value |
   |---|---|
   | `AWS_REGION` | `eu-central-1` |
   | `AWS_ROLE_ARN` | output of step 2 |
   | `AWS_ACCOUNT_ID` | `aws sts get-caller-identity --query Account --output text` |

4. In the build workflow, request the token and assume the role:
   ```yaml
   permissions:
     id-token: write
     contents: read
   steps:
     - uses: aws-actions/configure-aws-credentials@v4
       with:
         role-to-assume: ${{ secrets.AWS_ROLE_ARN }}
         aws-region: ${{ secrets.AWS_REGION }}
   ```

**Verify:** A push to `main` in the app repo logs `Assuming role with OIDC` and `aws ecr get-login-password` succeeds. The same workflow on a feature branch must fail with `Not authorized to perform sts:AssumeRoleWithWebIdentity`.

**Rollback:** `terraform destroy -target=module.github_oidc` (needs approval; hooks block it for agents). CI then cannot push images.

## Procedure: dispatch from the application repo

**When:** After the build workflow has pushed images to ECR.
**Who:** Owner of the app repo workflow.
**Time:** 10 minutes.

`update-image-tags.yml` lives in the platform repo and runs on `repository_dispatch` (type `app-image-built`). The build workflow must call it as its last step. GitHub's default token cannot dispatch to another repo, so create a token for that and store it in the app repo as `PLATFORM_REPO_DISPATCH_TOKEN`: a fine-grained PAT limited to the platform repo with **Contents: Read and write** (the dispatch API needs it).

**Steps:**
1. Add the last step of the build job (after the push succeeds):
   ```yaml
   - name: Notify platform repo
     env:
       GH_TOKEN: ${{ secrets.PLATFORM_REPO_DISPATCH_TOKEN }}
       SERVICES: customers-service vets-service   # services built in this run; use "all" for all 8
     run: |
       curl -fsS -X POST \
         -H "Authorization: Bearer ${GH_TOKEN}" \
         -H "Accept: application/vnd.github+json" \
         https://api.github.com/repos/MohamedSuheabDevops/petclinic-platform/dispatches \
         -d "{\"event_type\":\"app-image-built\",\"client_payload\":{\"sha\":\"${GITHUB_SHA::7}\",\"services\":\"${SERVICES}\"}}"
   ```
2. The application repo is read-only for this platform project, so this change is made in your fork of the app repo, outside this repo.

**Verify:** The platform repo's Actions tab shows an "Update Image Tags" run and a new commit `ci: update image tags to {sha} ({services})` on `main`.

**Rollback:** Delete the step. Tags can still be set by hand (see below).

## Image tag update mechanism

Decision (PETPLAT-87): `yq` edits `image.tag` in the per-service values file, then CI commits and pushes. Chosen over `sed` because it edits YAML structurally and cannot touch other `tag:` keys.

| Item | Behaviour |
|---|---|
| Trigger | `repository_dispatch`, type `app-image-built` (not `workflow_run`: the build runs in another repo) |
| Payload | `sha` (7-40 hex, shortened to 7 to match the `${GITHUB_SHA::7}` image tag), `services` (space-separated list; empty or `all` = all 8) |
| Edit | `yq -i '.image.tag = "<sha>"' helm-values/<service>.yaml` |
| Commit | `ci: update image tags to <sha> (<services>)`, pushed to the default branch |
| Idempotent | No diff means no commit |
| Serialised | `concurrency` group, so two builds never race on the push |
| Forbidden | No `kubectl`, no AWS credentials in this workflow |

The payload is untrusted: values pass through environment variables, `sha` must be hex, and every service name must be one of the 8 known names, otherwise the run fails before touching any file.

Manual equivalent (for testing or an emergency tag change):
```bash
SHA=abc1234
yq -i ".image.tag = \"${SHA}\"" helm-values/customers-service.yaml
git add helm-values/customers-service.yaml
git commit -m "ci: update image tags to ${SHA} (customers-service)"
git push origin main
```

## Security notes

- The payload `services` default of "all 8" assumes the build pushed all 8 images for that SHA. If it only built some, send the list; otherwise untouched services point to a tag that does not exist in ECR (`ImagePullBackOff`).
- Anyone with the dispatch token can change deployed tags. Keep it in app-repo secrets only, scope it to the platform repo, and rotate it (see `docs/secret-rotation.md` once written).
- The platform repo's default token needs `contents: write`; the workflow declares exactly that and nothing else.
- If `main` is branch-protected against direct pushes, the tag commit will be rejected. Allow the Actions bot to push, or switch to opening a PR.
