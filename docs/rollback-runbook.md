# Rollback Runbook

**Last Updated:** 2026-12-15
**Purpose:** How to roll a Petclinic service back to a previous version, in order of preference: Git revert (GitOps), ArgoCD rollback, then emergency `kubectl`/Helm fallbacks (PETPLAT-54).

## Table of Contents

1. [How a release reaches the cluster](#how-a-release-reaches-the-cluster)
2. [Choosing a rollback method](#choosing-a-rollback-method)
3. [Procedure: GitOps rollback (git revert)](#procedure-gitops-rollback-git-revert)
4. [Procedure: ArgoCD rollback](#procedure-argocd-rollback)
5. [Procedure: Emergency rollback (kubectl / Helm)](#procedure-emergency-rollback-kubectl--helm)
6. [Gotchas](#gotchas)
7. [Test status](#test-status)

## How a release reaches the cluster

```
app repo push to main -> build-push (ARM64 image, tag = 7-char SHA, pushed to ECR via OIDC role)
  -> repository_dispatch "app-image-built" {sha, services}
  -> platform repo: .github/workflows/update-image-tags.yml
       yq sets image.tag in helm-values/<service>.yaml, commits "ci: update image tags to <sha> (<services>)"
  -> ArgoCD sees the commit: dev auto-syncs, prod waits for a manual sync
```

The commit message names the SHA and the services, so the previous version of any service is always in `git log -p helm-values/<service>.yaml`. ECR keeps the 10 most recent tagged images per repository (`tagged_images_to_keep`), which is what makes a tag rollback possible. Going back further than 10 builds means rebuilding that commit. Verify the old tag still exists before reverting:

```bash
aws ecr describe-images --repository-name petclinic-{env}/{service} --image-ids imageTag={old-sha} --region eu-central-1
```

## Choosing a rollback method

| Situation | Method |
|---|---|
| Normal bad release, time to do it properly | GitOps rollback (Git is the source of truth, no drift) |
| Need the previous release NOW and ArgoCD is healthy (prod, manual sync) | ArgoCD rollback, then follow up with a git revert |
| ArgoCD or Git unavailable, or pods crash-looping and you need seconds | Emergency `kubectl rollout undo` / `helm rollback`, then reconcile Git |

## Procedure: GitOps rollback (git revert)

**When:** A release is bad and the previous image tag still exists in ECR.
**Who:** Anyone with push access to the platform repo (prod: on-call engineer or team lead; ArgoCD sync rights for prod).
**Time:** 5-10 minutes (dev), plus approval time (prod).

**Steps:**
1. Find the tag commit to undo:
   ```bash
   git log --oneline -n 10 -- helm-values/
   ```
2. Revert it (creates a new commit; never rewrite history):
   ```bash
   git revert --no-edit {tag-commit-sha}
   git push origin main
   ```
   To roll back one service out of a multi-service commit, edit that file back instead:
   ```bash
   git show {previous-commit}:helm-values/{service}.yaml > helm-values/{service}.yaml
   git add helm-values/{service}.yaml && git commit -m "revert: {service} image tag to {old-sha}" && git push origin main
   ```
3. Dev syncs automatically. For prod, approve the sync:
   ```bash
   argocd app sync {service}-prod
   ```

**Verify:**
- `argocd app get {service}-{env}` shows `Synced` and `Healthy`.
- The running tag is the old one: `kubectl get deploy {service} -n petclinic-{env} -o jsonpath='{.spec.template.spec.containers[0].image}'`.
- `kubectl rollout status deploy/{service} -n petclinic-{env}` completes; smoke test `/actuator/health` through the gateway.

**Rollback:** Revert the revert (`git revert {revert-commit-sha}`) to go forward again.

## Procedure: ArgoCD rollback

**When:** Fast return to the last good ArgoCD revision while Git still holds the bad tag.
**Who:** ArgoCD operator.
**Time:** 2-5 minutes.

**Steps:**
1. List revisions: `argocd app history {service}-{env}`.
2. Roll back: `argocd app rollback {service}-{env} {history-id}`.
3. **Dev has auto-sync, and ArgoCD refuses a rollback while auto-sync is on.** Pause it first, and re-enable it after the Git fix lands:
   ```bash
   argocd app set {service}-dev --sync-policy none
   argocd app rollback {service}-dev {history-id}
   # after the git revert is pushed:
   argocd app set {service}-dev --sync-policy automated --auto-prune --self-heal
   ```
   Prod uses manual sync, so `argocd app rollback` works directly.

**Verify:** Same as the GitOps procedure. The app shows `OutOfSync` afterwards because Git still has the bad tag. That is expected.

**Rollback:** `argocd app sync {service}-{env}` re-applies Git's version.

> Always follow an ArgoCD rollback with a git revert. Otherwise the next sync (or dev self-heal) redeploys the bad tag.

## Procedure: Emergency rollback (kubectl / Helm)

**When:** Pods are failing right now and Git/ArgoCD cannot be used quickly.
**Who:** On-call engineer with cluster access.
**Time:** 1-2 minutes.

**Steps:**
1. Undo the last Deployment rollout:
   ```bash
   kubectl rollout undo deployment/{service} -n petclinic-{env}
   kubectl rollout status deployment/{service} -n petclinic-{env}
   ```
   Or, for a release installed directly with Helm (not through ArgoCD):
   ```bash
   helm history {service} -n petclinic-{env}
   helm rollback {service} {revision} -n petclinic-{env} --wait
   ```
2. **Dev:** ArgoCD self-heal will put the bad tag back within minutes. Pause auto-sync first (`argocd app set {service}-dev --sync-policy none`), then do the git revert.
3. **Prod:** the cluster is now out of sync with Git until a git revert is pushed.

**Verify:** `kubectl get pods -n petclinic-{env} -l app.kubernetes.io/name={service}` shows the old ReplicaSet's pods Ready.

**Rollback:** `kubectl rollout undo` again, or `helm rollback` to the newer revision.

## Gotchas

- **One tag per service for both environments.** `image.tag` lives in `helm-values/<service>.yaml`, which dev and prod share. A tag commit therefore affects prod's desired state too, but prod only deploys on manual sync. Revert before syncing prod.
- **Database changes are not rolled back.** Reverting an image does not undo schema or data changes from the bad release. Check migrations before rolling back a service that owns tables (customers, visits, vets).
- **HPA-managed replicas** (prod) are not reset by a rollback: the Deployment has no `replicas` field when an HPA is on.
- **Order of services:** roll back in reverse start order (leaf services first, config-server and discovery-server last) if a release changed more than one service.

## Test status

Not yet exercised end to end (deploy bad image, revert, ArgoCD syncs): ArgoCD (E-17) is not installed in the cluster, so only the Helm side has been run. Run this drill when ArgoCD exists and record the result here: set a nonexistent tag on a dev service, let ArgoCD sync (pods go `ImagePullBackOff`), `git revert` the tag commit, confirm recovery.
