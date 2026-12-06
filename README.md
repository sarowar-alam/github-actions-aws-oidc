# github-actions-aws-oidc

Authenticate GitHub Actions to AWS with OpenID Connect (OIDC). No long-lived AWS access keys are stored in GitHub; each workflow run gets short-lived credentials from AWS STS.

## Status

| Item | State |
|---|---|
| IAM OIDC identity provider (`token.actions.githubusercontent.com`) | Done |
| IAM role trusted by this repository (`main` branch only) | Done |
| Pipeline [`oidc-test.yml`](.github/workflows/oidc-test.yml) assumes the role and runs `aws sts get-caller-identity` | Done, passing |
| Pipeline [`infra.yml`](.github/workflows/infra.yml) creates or deletes the 3-tier BMI tracker stack in `ap-south-1` | Implemented |

## How it works

```mermaid
sequenceDiagram
    participant GH as GitHub Actions run
    participant IdP as GitHub OIDC provider
    participant STS as AWS STS
    participant AWS as AWS APIs

    GH->>IdP: Request ID token (aud = sts.amazonaws.com)
    IdP-->>GH: Signed JWT (sub, aud, ref, repository, ...)
    GH->>STS: AssumeRoleWithWebIdentity(role ARN, JWT)
    STS->>STS: Validate signature and trust policy (aud, sub)
    STS-->>GH: Temporary credentials
    GH->>AWS: API calls with temporary credentials
```

## Setup

### 1. IAM OIDC identity provider (once per AWS account)

IAM -> Identity providers -> Add provider -> OpenID Connect

- Provider URL: `https://token.actions.githubusercontent.com`
- Audience: `sts.amazonaws.com`

### 2. IAM role

IAM -> Roles -> Create role -> Web identity, then select the provider above and audience `sts.amazonaws.com`.

This repository has **immutable OIDC subjects** enabled, so the token `sub` includes the numeric owner and repository IDs:

```text
repo:<OWNER>@<OWNER_ID>/<REPO>@<REPO_ID>:ref:refs/heads/main
```

Look up the IDs:

```bash
gh api repos/<OWNER>/<REPO> --jq '{repo_id: .id, owner_id: .owner.id}'
gh api repos/<OWNER>/<REPO>/actions/oidc/customization/sub   # shows sub_claim_prefix
```

Trust policy:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {
      "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"
    },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
        "token.actions.githubusercontent.com:sub": "repo:<OWNER>@<OWNER_ID>/<REPO>@<REPO_ID>:ref:refs/heads/main"
      }
    }
  }]
}
```

Permissions: attach a least-privilege policy for what the pipeline needs. Do not leave `AdministratorAccess` attached beyond initial testing.

### 3. GitHub repository variable

Settings -> Secrets and variables -> Actions -> Variables -> New repository variable

- Name: `AWS_ROLE_ARN`
- Value: `arn:aws:iam::<ACCOUNT_ID>:role/<ROLE_NAME>`

The ARN is not a secret, so a variable is used rather than a secret.

## Pipeline: `oidc-test.yml`

[.github/workflows/oidc-test.yml](.github/workflows/oidc-test.yml)

- Triggers: push to `main` and manual run (`workflow_dispatch`, run it from `main`).
- `permissions: id-token: write` is required for GitHub to issue the OIDC token; `contents: read` is the minimum for the repository.
- `aws-actions/configure-aws-credentials@v4` exchanges the token for temporary credentials by assuming `vars.AWS_ROLE_ARN`.
- `aws sts get-caller-identity` proves the assumed identity. A passing run prints an ARN like `arn:aws:sts::<ACCOUNT_ID>:assumed-role/<ROLE_NAME>/GitHubActions`.

Run it manually:

```bash
gh workflow run oidc-test.yml --ref main
gh run watch
```

## Pipeline: `infra.yml` (BMI tracker on AWS)

Manual workflow (Actions -> bmi-tracker-infra -> Run workflow, from `main`) with an `action` input:

- `create`: builds everything and deploys the app, then prints the site URL (ALB DNS name, HTTP) in the job summary.
- `delete`: removes everything the pipeline created. Set `confirm_delete` to `bmi-tracker` or the run is refused.

Both actions are idempotent. Running `create` twice converges on the same stack and redeploys the app; running `delete` twice, or after a half-finished `create`, finishes the cleanup. A `concurrency` group stops two runs from overlapping.

```mermaid
flowchart LR
    U[Browser] -->|HTTP 80| ALB[ALB - public subnets 1a/1b]
    ALB --> FE[frontend EC2 - nginx + React build]
    FE -->|/api :3000| BE[backend EC2 - Node API]
    BE -->|:5432| DB[(db EC2 - PostgreSQL)]
    subgraph priv [Private subnet 1a]
        FE
        BE
        DB
    end
    NAT[NAT gateway] -.outbound only.-> Internet
    FE -.-> NAT
    BE -.-> NAT
    DB -.-> NAT
```

Created resources (all tagged `Project=bmi-tracker`, `ManagedBy=github-actions`): VPC `10.20.0.0/16`, two public subnets, one private subnet, internet gateway, NAT gateway + Elastic IP, route tables, two security groups, three `t3.small` Ubuntu 24.04 instances (fixed IPs `10.20.2.10/11/12`), target group, ALB, HTTP:80 listener, and the SSM SecureString `/bmi-tracker/db-password`.

How it works:

- Instances use the existing instance profile `batch15-SSM-role` (never created or deleted here). There is no SSH and no key pair; use Session Manager to get a shell.
- The app is deployed with SSM Run Command: each instance clones this public repo at the run's commit SHA and runs [`deploy/scripts/<tier>.sh`](deploy/scripts), in the order db, backend, frontend.
- The DB password is generated once and stored in SSM Parameter Store; the instances read it themselves, so it is never in the repo, the logs or the instance user data.
- The app instances share one security group that allows traffic only from itself plus port 80 from the ALB group. They have no public IPs.
- The pipeline finishes only after the target is healthy and `http://<alb-dns>/api/measurements` answers through the ALB.

Notes:

- Delete destroys the database instance and its data. There are no backups.
- The NAT gateway, ALB and three instances are billed per hour while the stack exists; delete it when you are done.
- Delete ends by re-checking every resource type directly and fails the run if anything tagged `Project=bmi-tracker` is left; re-run delete to finish.
- The pipeline needs the repo to be public, because the instances clone it anonymously.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | The token `sub` or `aud` does not match the trust policy. Print the claims (see below) and compare. Common causes: immutable `sub` format (owner and repo IDs), a different branch, `pull_request` or `environment:` runs. |
| `Credentials could not be loaded` / no OIDC token | `permissions: id-token: write` is missing on the workflow or job. |
| Variable is empty | `AWS_ROLE_ARN` was created as an Environment name or a secret. It must be a repository variable (or an environment variable, with `environment:` set on the job). |

Print the claims a run actually presents (non-secret), as a temporary step before the credentials step:

```yaml
- name: Show OIDC claims
  run: |
    T=$(curl -sS -H "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
      "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=sts.amazonaws.com" | jq -r .value)
    p=$(echo "$T" | cut -d. -f2 | tr '_-' '/+')
    while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done
    echo "$p" | base64 -d | jq '{sub, aud, ref, repository, event_name}'
```

## Security notes

- No AWS keys or secrets are stored in GitHub.
- Trust is scoped to one repository and one branch with `StringEquals`; never use `repo:<OWNER>/*` or omit the `sub` condition.
- Protect `main` (required reviews) and use CODEOWNERS on `.github/workflows/`, since anyone who can change the workflow on `main` can assume the role.
- For more accounts or environments, create one role per account and environment, and use GitHub Environments with protection rules (the `sub` becomes `...:environment:<name>`).

## Next steps

- Replace `AdministratorAccess` with a least-privilege policy (EC2, ELB, SSM, `iam:PassRole` for `batch15-SSM-role`).
- Move to the current major version of `aws-actions/configure-aws-credentials` (v4 runs on a deprecated Node.js 20 runtime).
- Add real deployment pipelines that reuse the same role pattern.
