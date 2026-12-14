# Live test of workload identity

The workflow `live-workload-identity.yml` signs in from GitHub Actions without a
key and runs the Pub/Sub live test twice: once with the exchanged token itself,
and once acting as a service account. It runs when started by hand, or when a
branch whose name starts with `live-test/` is pushed. GitHub only offers to start
it by hand once the workflow is on the default branch.

## Set up

Google only accepts runs of this workflow, in this repository, that were started by
the GitHub account you set it up with. Such a run can read, change and delete every
Pub/Sub topic and subscription in the project, so use a project where that is
acceptable, ideally one with nothing else in it. Code that you push to a
`live-test/` branch gets this access too, so review other people's changes first.

Run this once, with `gcloud` and `gh` signed in. Replace the first two values.
Check the output: the commands after a failed one still run.

```sh
PROJECT=my-project
REPO=owner/repository

NUMBER=$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')
REPO_ID=$(gh api "repos/$REPO" --jq .id)
USER_ID=$(gh api user --jq .id)
POOL="projects/$NUMBER/locations/global/workloadIdentityPools/zig-live-test"
REPOSITORY="principalSet://iam.googleapis.com/$POOL/attribute.repository_id/$REPO_ID"
ROBOT="zig-live-test@$PROJECT.iam.gserviceaccount.com"

gcloud services enable iam.googleapis.com iamcredentials.googleapis.com \
  sts.googleapis.com pubsub.googleapis.com --project="$PROJECT"

# Trust GitHub Actions, but only this workflow of this repository, started by you.
CONDITION="assertion.repository_id=='$REPO_ID' && assertion.actor_id=='$USER_ID' && assertion.workflow_ref.startsWith('$REPO/.github/workflows/live-workload-identity.yml@')"
gcloud iam workload-identity-pools create zig-live-test \
  --project="$PROJECT" --location=global
gcloud iam workload-identity-pools providers create-oidc github \
  --project="$PROJECT" --location=global --workload-identity-pool=zig-live-test \
  --issuer-uri=https://token.actions.githubusercontent.com \
  --attribute-mapping='google.subject=assertion.sub,attribute.repository_id=assertion.repository_id' \
  --attribute-condition="$CONDITION"

# Let runs that Google accepts use Pub/Sub, directly and as a service account.
# If the new service account is not found, wait a few seconds and repeat this part.
gcloud iam service-accounts create zig-live-test --project="$PROJECT"
for MEMBER in "$REPOSITORY" "serviceAccount:$ROBOT"; do
  gcloud projects add-iam-policy-binding "$PROJECT" \
    --member="$MEMBER" --role=roles/pubsub.editor --condition=None
done
gcloud iam service-accounts add-iam-policy-binding "$ROBOT" --project="$PROJECT" \
  --member="$REPOSITORY" --role=roles/iam.workloadIdentityUser

# Tell the workflow about it. None of these values is secret.
gh variable set GCP_PROJECT --repo "$REPO" --body "$PROJECT"
gh variable set GCP_WORKLOAD_IDENTITY_PROVIDER --repo "$REPO" --body "$POOL/providers/github"
gh variable set GCP_SERVICE_ACCOUNT --repo "$REPO" --body "$ROBOT"
```

New permissions can take a few minutes to work.

## Remove

With the same values set:

```sh
for MEMBER in "$REPOSITORY" "serviceAccount:$ROBOT"; do
  gcloud projects remove-iam-policy-binding "$PROJECT" \
    --member="$MEMBER" --role=roles/pubsub.editor --condition=None
done
gcloud iam service-accounts delete "$ROBOT" --project="$PROJECT"
gcloud iam workload-identity-pools delete zig-live-test \
  --project="$PROJECT" --location=global
for NAME in GCP_PROJECT GCP_WORKLOAD_IDENTITY_PROVIDER GCP_SERVICE_ACCOUNT; do
  gh variable delete "$NAME" --repo "$REPO"
done
```

Google keeps a deleted pool for 30 days, and its name stays taken. To set this up
again in that time, restore the pool with `gcloud iam workload-identity-pools
undelete` instead of creating it.
