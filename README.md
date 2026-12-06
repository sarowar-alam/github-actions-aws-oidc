# BMI Health Tracker on AWS with GitHub Actions and OIDC

[![bmi-tracker-infra](https://github.com/sarowar-alam/github-actions-aws-oidc/actions/workflows/infra.yml/badge.svg)](https://github.com/sarowar-alam/github-actions-aws-oidc/actions/workflows/infra.yml)

A complete, repeatable example of deploying a three-tier web application to AWS from GitHub Actions **without storing any AWS access keys**. A single manual workflow creates the whole environment in `ap-south-1` and deploys the app; the same workflow with one input changed deletes everything it created.

- [What you get](#what-you-get)
- [Architecture](#architecture)
- [Repository layout](#repository-layout)
- [Prerequisites](#prerequisites)
- [Part 1: One-time setup (OIDC trust between GitHub and AWS)](#part-1-one-time-setup-oidc-trust-between-github-and-aws)
- [Part 2: Create the environment](#part-2-create-the-environment)
- [Part 3: Delete the environment](#part-3-delete-the-environment)
- [How the pipeline works](#how-the-pipeline-works)
- [The application](#the-application)
- [Configuration reference](#configuration-reference)
- [Troubleshooting](#troubleshooting)
- [Cost and security notes](#cost-and-security-notes)

## What you get

| Workflow | Purpose |
|---|---|
| [`oidc-test.yml`](.github/workflows/oidc-test.yml) | Smoke test for the OIDC setup. Assumes the AWS role and prints the caller identity. |
| [`infra.yml`](.github/workflows/infra.yml) | Manual pipeline with a `create` / `delete` choice. Builds or removes the whole stack and deploys the application. |

Key properties of `infra.yml`:

- **Keyless:** GitHub issues a short-lived token per run; AWS exchanges it for temporary credentials through an IAM role.
- **Idempotent:** running `create` twice converges on the same stack (no duplicates) and redeploys the app; running `delete` twice, or after a half-finished `create`, finishes the cleanup.
- **Complete cleanup:** `delete` removes every resource the pipeline created and then verifies nothing tagged `Project=bmi-tracker` is left. It never touches resources it did not create.
- **Private by default:** the three application servers have no public IP and no SSH. Only the load balancer is reachable from the internet.

## Architecture

```mermaid
flowchart LR
    user([Browser]) -->|"HTTP :80"| alb
    subgraph vpc["VPC 10.20.0.0/16 (ap-south-1)"]
        subgraph public["Public subnets (1a and 1b)"]
            alb["Application Load Balancer<br/>bmi-tracker-alb"]
            nat["NAT gateway"]
        end
        subgraph private["Private subnet (1a)"]
            fe["frontend EC2 - 10.20.2.10<br/>nginx + React build"]
            be["backend EC2 - 10.20.2.11<br/>Node.js API :3000"]
            db["db EC2 - 10.20.2.12<br/>PostgreSQL :5432"]
        end
    end
    alb -->|"target group :80"| fe
    fe -->|"/api/*"| be
    be -->|":5432"| db
    fe -. outbound only .-> nat
    be -. outbound only .-> nat
    db -. outbound only .-> nat
    nat --> igw["Internet gateway"]
```

Request path: the browser calls the ALB DNS name, the ALB forwards to the frontend instance, nginx serves the React build and proxies `/api/*` to the backend, and the backend talks to PostgreSQL. The NAT gateway gives the private instances outbound access only (package installs, `git clone`, SSM agent).

### Resources created

Every resource is tagged `Project=bmi-tracker`, `ManagedBy=github-actions` and `Name=bmi-tracker-<component>`.

| Component | Details |
|---|---|
| VPC | `10.20.0.0/16`, DNS support and hostnames enabled |
| Subnets | Public `10.20.0.0/24` (1a) and `10.20.1.0/24` (1b); private `10.20.2.0/24` (1a) |
| Internet gateway, NAT gateway, Elastic IP | NAT gateway sits in the public 1a subnet |
| Route tables | Public: `0.0.0.0/0` to the internet gateway. Private: `0.0.0.0/0` to the NAT gateway |
| Security group `alb` | Inbound TCP 80 from `0.0.0.0/0` |
| Security group `app` | Inbound: all traffic from itself, TCP 80 from the `alb` group. Shared by all three instances |
| EC2 instances | 3 x `t3.small`, Ubuntu 24.04 (latest Canonical AMI), 20 GiB encrypted gp3, IMDSv2 required, no key pair, no public IP |
| Target group and ALB | HTTP:80, health check `GET /` on the frontend instance, internet-facing ALB across both public subnets |
| SSM parameter | `/bmi-tracker/db-password` (SecureString, generated once) |

| Tier | Role tag | Private IP | Software | Listens on |
|---|---|---|---|---|
| Frontend | `frontend` | `10.20.2.10` | nginx, React build (Vite) | 80 |
| Backend | `backend` | `10.20.2.11` | Node.js 22, Express | 3000 |
| Database | `db` | `10.20.2.12` | PostgreSQL | 5432 (VPC only) |

All three instances use an **existing** IAM instance profile (default `batch15-SSM-role`) that grants SSM access. The pipeline never creates, changes or deletes it.

## Repository layout

```text
.
├── .github/workflows/
│   ├── infra.yml            # create / delete pipeline (manual)
│   └── oidc-test.yml        # OIDC smoke test
├── deploy/
│   ├── aws/infra.sh         # creates / deletes all AWS resources (AWS CLI)
│   └── scripts/
│       ├── common.sh        # shared helpers (Node.js, AWS CLI, DB password lookup)
│       ├── db.sh            # database tier setup
│       ├── backend.sh       # backend tier setup (systemd service)
│       └── frontend.sh      # frontend tier setup (nginx)
├── backend/                 # Node.js / Express API
├── frontend/                # React / Vite single-page app
├── database/migrations/     # SQL schema
└── README.md
```

## Prerequisites

| Requirement | Notes |
|---|---|
| AWS account and permission to create IAM roles | Needed once, for Part 1 |
| GitHub repository with Actions enabled | The repository must be **public**, because the instances clone it anonymously. For a private repository, change the clone step in [`infra.sh`](deploy/aws/infra.sh) to use a deploy token |
| IAM instance profile with the `AmazonSSMManagedInstanceCore` policy | Default name is `batch15-SSM-role`. To use another name, change `INSTANCE_PROFILE` in [`infra.sh`](deploy/aws/infra.sh) |
| AWS CLI and GitHub CLI (optional) | Only for the command-line alternatives shown below |

## Part 1: One-time setup (OIDC trust between GitHub and AWS)

```mermaid
sequenceDiagram
    participant GH as GitHub Actions run
    participant IdP as GitHub OIDC provider
    participant STS as AWS STS
    participant AWS as AWS APIs

    GH->>IdP: Request ID token (audience sts.amazonaws.com)
    IdP-->>GH: Signed JWT (sub, aud, ref, repository, ...)
    GH->>STS: AssumeRoleWithWebIdentity(role ARN, JWT)
    STS->>STS: Validate signature and trust policy (aud, sub)
    STS-->>GH: Temporary credentials
    GH->>AWS: API calls with temporary credentials
```

### Step 1: Create the IAM OIDC identity provider (once per AWS account)

IAM -> Identity providers -> Add provider -> OpenID Connect

- Provider URL: `https://token.actions.githubusercontent.com`
- Audience: `sts.amazonaws.com`

### Step 2: Find the values for the trust policy

This repository uses GitHub's **immutable subject** format, so the token `sub` contains the numeric owner and repository IDs. Look them up:

```bash
gh api repos/<OWNER>/<REPO> --jq '{repo_id: .id, owner_id: .owner.id}'
gh api repos/<OWNER>/<REPO>/actions/oidc/customization/sub    # shows sub_claim_prefix
```

The subject for a run on `main` is:

```text
repo:<OWNER>@<OWNER_ID>/<REPO>@<REPO_ID>:ref:refs/heads/main
```

If `use_immutable_subject` is `false` for your repository, use the plain form `repo:<OWNER>/<REPO>:ref:refs/heads/main` instead.

### Step 3: Create the IAM role

IAM -> Roles -> Create role -> Web identity -> select the provider above, audience `sts.amazonaws.com`. Name it, for example, `github-actions-aws-oidc`, then replace its trust policy with:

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

Use `StringEquals` with an exact `sub`. Never use `repo:<OWNER>/*` or leave the `sub` condition out: any repository could then assume the role.

### Step 4: Attach permissions to the role

`infra.yml` creates and deletes VPC, EC2, ELB and SSM resources and must pass the instance profile role to EC2. For a first run, a broad policy such as `AdministratorAccess` is the simplest. For anything beyond a sandbox, replace it with a least-privilege policy covering:

- EC2 and VPC actions limited to `ap-south-1`
- Elastic Load Balancing v2 actions
- SSM `SendCommand`, `GetCommandInvocation`, `DescribeInstanceInformation`, and parameter access for `/bmi-tracker/*` and Canonical's public AMI parameters
- `iam:GetInstanceProfile` and `iam:PassRole` for the instance profile's role only

### Step 5: Store the role ARN in GitHub

Settings -> Secrets and variables -> Actions -> **Variables** -> New repository variable

- Name: `AWS_ROLE_ARN`
- Value: `arn:aws:iam::<ACCOUNT_ID>:role/<ROLE_NAME>`

It must be a repository **variable** (not an Environment name, not a secret). The ARN is not sensitive.

### Step 6: Test the setup

Run the `oidc-test` workflow (Actions -> oidc-test -> Run workflow, branch `main`), or:

```bash
gh workflow run oidc-test.yml --ref main
gh run watch
```

A passing run prints `arn:aws:sts::<ACCOUNT_ID>:assumed-role/<ROLE_NAME>/GitHubActions`. If it fails, see [Troubleshooting](#troubleshooting).

## Part 2: Create the environment

1. Open **Actions -> bmi-tracker-infra -> Run workflow**.
2. Select the `main` branch (the trust policy only allows `main`).
3. Set the inputs:

   | Input | Value |
   |---|---|
   | `action` | `create` |
   | `confirm_delete` | leave empty |

4. Click **Run workflow** and open the run.

Command-line alternative:

```bash
gh workflow run infra.yml --ref main -f action=create
gh run watch
```

When the run finishes successfully, the job summary and the log end with:

```text
READY: http://bmi-tracker-alb-<id>.ap-south-1.elb.amazonaws.com
```

Open that URL in a browser: this is the application. The run only reports success after the target is healthy **and** `/api/measurements` answers through the load balancer, so a green run means the whole path (ALB, nginx, API, database) works.

You can run `create` again at any time. It reuses what exists, creates only what is missing, and redeploys the application at the current commit. Existing database data is kept.

## Part 3: Delete the environment

1. Open **Actions -> bmi-tracker-infra -> Run workflow**, branch `main`.
2. Set the inputs:

   | Input | Value |
   |---|---|
   | `action` | `delete` |
   | `confirm_delete` | `bmi-tracker` (exactly, lowercase, with the hyphen) |

3. Click **Run workflow**.

Command-line alternative:

```bash
gh workflow run infra.yml --ref main -f action=delete -f confirm_delete=bmi-tracker
gh run watch
```

A successful delete ends with `DELETED: nothing tagged bmi-tracker remains`. If anything is left, the run fails and lists it; run `delete` again to finish.

Notes:

- Delete is refused unless `confirm_delete` is exactly `bmi-tracker`.
- Delete destroys the database server and **all of its data**. There are no backups.
- Delete only removes resources carrying the pipeline tags. The instance profile, IAM role, OIDC provider and anything else in the account are left alone.
- Messages such as `waiting (1/20): ... ResourceInUse` during delete are normal; the script retries while AWS releases dependencies (for example load balancer network interfaces).

## How the pipeline works

### Workflow ([`infra.yml`](.github/workflows/infra.yml))

| Setting | Purpose |
|---|---|
| `on: workflow_dispatch` | Manual trigger only, with the `action` and `confirm_delete` inputs |
| `permissions: id-token: write` | Allows the run to request the OIDC token |
| `concurrency: bmi-tracker-infra` | Only one create or delete runs at a time; a second run waits instead of overlapping |
| Confirmation step | Fails a `delete` run unless `confirm_delete` is `bmi-tracker` |
| `aws-actions/configure-aws-credentials` | Assumes `vars.AWS_ROLE_ARN` through OIDC in `ap-south-1` |
| `bash deploy/aws/infra.sh <action>` | Does the actual work |

### Create sequence ([`infra.sh`](deploy/aws/infra.sh))

```mermaid
flowchart TD
    A[Validate commit SHA, repo URL, instance profile] --> B[VPC, subnets, internet gateway]
    B --> C[Elastic IP and NAT gateway]
    C --> D[Route tables and associations]
    D --> E[Security groups and rules]
    E --> F[DB password in SSM Parameter Store]
    F --> G[Launch db, backend, frontend instances]
    G --> H[Target group, register frontend, ALB, listener]
    H --> I[Wait for SSM agents online]
    I --> J[SSM Run Command: db.sh]
    J --> K[SSM Run Command: backend.sh]
    K --> L[SSM Run Command: frontend.sh]
    L --> M[Wait for healthy target and smoke test through the ALB]
```

Each step first looks the resource up by its tags or name and creates it only if missing. That is what makes `create` safe to repeat.

### How the application gets onto the instances

There is no SSH and no user data. The pipeline uses **SSM Run Command**: each instance clones this repository at the run's commit SHA and runs its tier script.

| Script | What it does |
|---|---|
| [`db.sh`](deploy/scripts/db.sh) | Installs PostgreSQL, listens on the private IP, allows only the VPC CIDR, creates the role and database, applies [`001_create_measurements.sql`](database/migrations/001_create_measurements.sql) |
| [`backend.sh`](deploy/scripts/backend.sh) | Installs Node.js, runs `npm ci`, writes the environment file (including `DATABASE_URL`), runs the API as a `systemd` service under a dedicated user |
| [`frontend.sh`](deploy/scripts/frontend.sh) | Installs nginx and Node.js, builds the React app, serves it, and proxies `/api/` to the backend |

The database password is generated once by the pipeline and stored as an SSM SecureString. The instances read it themselves with their instance profile, so it never appears in the repository, the workflow logs or the instance user data.

### Delete sequence

Reverse order, waiting for each step: load balancer, target group, instances, NAT gateway, Elastic IP, route tables, security groups (rules removed first, because they reference each other), internet gateway, subnets, VPC, leftover volumes, SSM parameter. Finally it re-checks every resource type directly and fails if anything tagged `Project=bmi-tracker` remains.

## The application

A small BMI and calorie tracker.

| Layer | Technology | Location |
|---|---|---|
| Frontend | React 18, Vite, Chart.js | [`frontend/`](frontend) |
| Backend | Node.js, Express, `pg` | [`backend/`](backend) |
| Database | PostgreSQL | [`database/migrations/`](database/migrations) |

API (reachable through the load balancer under `/api`):

| Method and path | Description |
|---|---|
| `POST /api/measurements` | Validates input, calculates BMI, BMR and daily calories, stores a row |
| `GET /api/measurements` | Latest measurements first (`limit` up to 100, `offset`) |
| `GET /api/measurements/trends` | Average BMI per day for the last `days` (1 to 365, default 30) |

The backend also serves `/health`, but nginx only proxies `/api/*`, so it is not exposed through the load balancer.

Run it locally:

```bash
# database: create a database and apply database/migrations/001_create_measurements.sql
cd backend && cp .env.example .env     # edit DATABASE_URL, then:
npm ci && npm run dev                  # API on :3000
cd ../frontend && npm ci && npm run dev  # UI on :5173, proxies /api to :3000
```

## Configuration reference

Defaults live at the top of [`deploy/aws/infra.sh`](deploy/aws/infra.sh).

| Variable | Default | Meaning |
|---|---|---|
| `AWS_REGION` (env) | `ap-south-1` | Region. The workflow also sets `aws-region: ap-south-1`; change both. Subnet AZs are derived as `<region>a` and `<region>b` |
| `PROJECT` | `bmi-tracker` | Name prefix and the `Project` tag value. If you change it, also update the confirmation text in [`infra.yml`](.github/workflows/infra.yml) |
| `INSTANCE_TYPE` | `t3.small` | EC2 size for all three tiers |
| `INSTANCE_PROFILE` | `batch15-SSM-role` | Existing instance profile with SSM access |
| `VPC_CIDR`, `*_CIDR` | `10.20.0.0/16` and /24 subnets | Network ranges |
| `FRONTEND_IP`, `BACKEND_IP`, `DB_IP` | `10.20.2.10`, `.11`, `.12` | Fixed private IPs, used for service-to-service configuration |
| `REPO_URL` | the current repository | Cloned by the instances; set by the workflow |

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | The token `sub` or `aud` does not match the trust policy. Typical causes: immutable `sub` format (owner and repo IDs missing), running from a branch other than `main`, a pull request or Environment run. Print the claims (below) and compare |
| `Credentials could not be loaded` | `permissions: id-token: write` is missing on the workflow or job |
| `AWS_ROLE_ARN` is empty | It was created as an Environment name or a secret. Create it as a repository variable |
| `infra.yml` is not listed under Actions | The workflow file must exist on the default branch (`main`) |
| Delete run fails immediately | `confirm_delete` is not exactly `bmi-tracker` |
| `create` fails at "waiting for SSM agents" | The instances cannot reach SSM. Check that the instance profile has `AmazonSSMManagedInstanceCore` and that the NAT gateway and private route exist |
| `create` fails during a `deploy` step | The log prints the instance's script output. Open a shell with Session Manager (EC2 -> Connect -> Session Manager) and check `journalctl -u bmi-backend` or `/var/log/nginx/error.log` |
| Target stays unhealthy | Confirm the frontend instance serves `http://127.0.0.1/` and the `app` security group allows port 80 from the `alb` group |
| Delete reports leftovers | Run `delete` again; some dependencies (network interfaces) release slowly |
| A target group or ALB with a similar name is still in the account | The pipeline only deletes resources tagged `ManagedBy=github-actions`. Anything else was created by hand and must be removed manually |

Print the claims a run presents (temporary step, before the credentials step):

```yaml
- name: Show OIDC claims
  run: |
    T=$(curl -sS -H "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
      "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=sts.amazonaws.com" | jq -r .value)
    p=$(echo "$T" | cut -d. -f2 | tr '_-' '/+')
    while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done
    echo "$p" | base64 -d | jq '{sub, aud, ref, repository, event_name}'
```

## Cost and security notes

**Cost:** the NAT gateway, the ALB, the Elastic IP and three `t3.small` instances are billed per hour while the stack exists. Run `delete` when you are not using it.

**Security design**

- No long-lived AWS credentials anywhere; the role is assumable only from this repository's `main` branch.
- Application servers are in a private subnet with no public IPs and no SSH; access is through Session Manager.
- The shared `app` security group allows traffic only from itself and port 80 from the load balancer; the database accepts connections only from inside the VPC.
- The DB password is generated at create time and stored in SSM Parameter Store, never in the repository.
- Protect `main` (required reviews) and add CODEOWNERS for `.github/workflows/` and `deploy/`: anyone who can change those files on `main` can act with the role's permissions.

**Known limitations and next steps**

- HTTP only on the ALB DNS name; add a domain and an ACM certificate for HTTPS.
- One private subnet, one NAT gateway and a single instance per tier, so there is no high availability.
- PostgreSQL runs on an EC2 instance without backups. Use RDS for anything that must keep its data.
- Replace `AdministratorAccess` on the OIDC role with a least-privilege policy.
- The actions are used at `@v4`, which runs on a deprecated Node.js 20 runtime; move to the current major versions.
- The weight field in the form accepts values from 1 kg, while the database requires more than 20 kg, so values from 1 to 20 return a generic error.
