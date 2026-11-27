# rosa_hcp.sh — SNO in an existing ROSA VPC (menu 7)

| Field | Value |
|-------|-------|
| **Script** | `rosa_hcp.sh` |
| **Version** | **v1.29.0** (`SCRIPT_VERSION` at top of script) |
| **State directory** | the script folder (`pull-secret.json`, `sno.env`, bastion PEM key, `gm-sno-*/auth/`, `*.install.log`) |
| **Menu** | Main menu **7** → SNO submenu **1–9** (no command line required) |

**Scenario:** a **ROSA HCP** cluster is already *Ready* in a VPC; you add **1–5 SNO** clusters (IPI on the bastion) in the **same VPC**, on **dedicated subnets** (not the ROSA worker subnets).

The SNO submenu **does not modify ROSA**: no worker deletion, no changes to the hub IAM, no `rosa delete` on the existing cluster.

> Some prompts and messages of the script are in Italian. This document quotes them as they appear and adds the English meaning.

---

## Access (bastion and SNO clusters)

SNO APIs are **private** (`*.sno.internal`): `oc` from a laptop on the public Internet usually does **not** work. Use the **bastion** in the VPC (the same VPC as ROSA).

### Bastion SSH

```bash
cd <script folder>
ssh -i gm-sno-2611102312-bastion.pem ec2-user@<BASTION_PUBLIC_IP>
# IP and key: sno.env (BASTION_PUBLIC_IP, BASTION_KEY_NAME)
# Or: menu 7 → 5 (Cluster information)
```

The OpenSSH *post-quantum* warning is harmless; optionally use `ssh -o LogLevel=ERROR …`.

### OpenShift on the bastion

```bash
export KUBECONFIG=~/gm-sno-2611110211-1/auth/kubeconfig   # use the real cluster name
oc get nodes
oc get clusterversion
```

**Do not use** `oc login … --insecure-skip-tls-verify` until the installation is complete (`Install complete` in the log). During bootstrap or on a broken cluster you will see **404** on oauth, or `oc get nodes` not answering.

### Public + private network, one ingress (deploy 3 / 4, choice 2)

Same as ROSA on a public network: the VPC already has both subnets. The SNO node is in the **private** one; the only default ingress is the NLB in the **public** one (`publish: External`).

When asked during the deployment, enter a Route 53 hosted zone that is **already delegated** (e.g. `lab.example.com`). The script does not create the zone. Console and applications:

```text
https://console-openshift-console.apps.<cluster>.lab.example.com
https://<app>.apps.<cluster>.lab.example.com
```

Choice **1** is the previous model: `*.sno.internal` and bastion.

### Second ingress (menu 7 → 9, afterwards)

It is not part of the installation. Once the cluster is ready, option **9** adds one more IngressController on **another** Route 53 zone. The default ingress does not move.

Kubeconfig on the laptop (after the installation):

```bash
./rosa_hcp.sh sno-sync-credentials
export KUBECONFIG=$PWD/gm-sno-2611110211-1/auth/kubeconfig
```

### Bastion: keep m7i.xlarge after the deployment?

| Phase | Recommended type |
|-------|------------------|
| **2 or more parallel IPI installations** | **m7i.xlarge** (the script resizes from t3 if needed) |
| **Daily use** (SSH + `oc` only, no reinstallation) | **t3.large** or **t3.xlarge** — enough RAM/CPU |

To cut costs **after** the deployment: switch to **t3.large** from the EC2 console or with `modify-instance-attribute`, and keep the bastion **stopped** when you do not need it (keep the EIP).

**Indicative cost for 1 week (us-east-2, On-Demand Linux, 168 h)** — verify with the [AWS Pricing Calculator](https://calculator.aws/):

| Instance | ~$/hour | ~$/week |
|----------|---------|---------|
| **t3.large** (idle bastion) | 0.08 | **~14** |
| **t3.xlarge** | 0.17 | **~29** |
| **m7i.xlarge** (bastion) | 0.40 | **~67** |
| **r6i.xlarge** (1 SNO master, default) | 0.25 | **~42** × **per cluster** |

New SNOs default to **r6i.xlarge** (4 vCPU / 32 GiB). An existing master keeps the type it was installed with until you change the EC2 instance.

---

## Prerequisites

| Requirement | Notes |
|-------------|-------|
| `pull-secret.json` | In the script folder ([Red Hat pull secret](https://console.redhat.com/openshift/install/pull-secret)) |
| `aws configure` / credentials | Same account as the ROSA VPC |
| `rosa login` | Only if you already use ROSA from the script; not needed to reinstall SNO if ROSA is already up |
| Bash ≥ 4.4 | On macOS: `/opt/homebrew/bin/bash ./rosa_hcp.sh` |
| EC2 quota | 2× SNO `r6i.xlarge` + bastion `m7i.xlarge` (automatic resize for parallel installs) |

---

## Menu-only procedure (repeatable)

### 1. Main menu → **7** (SNO on AWS)

### 2. SNO submenu → **1** (Prerequisites)

Checks AWS, `jq`, `pull-secret.json`.

### 3. SNO submenu → **2** (Network)

1. **2** = Use an existing VPC (ROSA)
2. Select the hub VPC (e.g. tag `gm-hub-…` / ROSA stack)
3. **2** = **Create a dedicated `/24` subnet pair** (recommended — do not share the ROSA worker subnets)
4. If `sno.env` already exists, confirm the overwrite (the question comes before any subnet is created)

Two Route 53 zones, public and private, are created for `sno.internal` (or the chosen domain).

> If the VPC **already has a private zone with the same name** (for example from a LAB or a previous adoption), AWS rejects a second one: the script stops. The subnets just created are recorded in `sno.env` and are removed from submenu **6 → 1**.

### 4. SNO submenu → **3** (Deploy)

1. Confirm the state → **y**
2. `Quanti cluster SNO?` ("How many SNO clusters?") → e.g. **2**
3. `Install parallelo sul bastion?` ("Install in parallel on the bastion?") → **Enter** (default **yes**, ~45 min in total)
4. `Quanti install simultanei?` ("How many installs at the same time?") → **Enter** (= 2)
5. OpenShift version → e.g. **4.22.12** (aligned with the lab)
6. Master instance type → **1** (`r6i.xlarge`, default, 4 vCPU / 32 GiB)

The script:

- Creates or reuses the `bastion-host-sno` bastion in the ROSA VPC
- For parallel installs: upgrades the bastion to **m7i.xlarge** if it was `t3.*`
- For the 2nd cluster: creates a **new subnet pair** in the same VPC
- Installs **only** through `rosa_hcp.sh` on the bastion (`sno-bastion-create-cluster`)
- Log per cluster (parallel installs): `<cluster-name>.install.log` in the script folder
- Kubeconfig on the laptop: `<cluster-name>/auth/`

**Indicative times**

| Mode | Duration |
|------|----------|
| 2 SNO in **parallel** | ~45–55 min |
| 2 SNO **sequentially** | ~80–100 min |

### 5. Verification — submenu **5** (Cluster information)

Shows the `sno.env` state, the masters on AWS and the kubeconfig paths.

If the installation finished on the bastion but files are missing on the laptop:

```bash
./rosa_hcp.sh sno-sync-credentials
```

---

## Naming and state

- Multi-cluster batch: `gm-sno-YYMMDDHHMM-1`, `…-2`, …
- `sno.env`: `SNO_DEPLOY_COUNT`, `SNO_READY_CLUSTERS`, `CLUSTER_NAME` (active slot)
- **Do not use option 8** (clear failed) on a **Ready** cluster — the script asks which cluster and refuses if `SNO_READY_*=yes` (force only with `SNO_FORCE_CLEAR=yes`).

---

## If the network or the deployment stops

The phase stops at the **first failed step**, with a message that names it. Network and bastion resource IDs are written to `sno.env` as soon as each resource is created.

- **Incomplete network (option 2):** remove it from submenu **6 → 1**, then run **2** again.
- **Interrupted deployment (option 3):** fix the cause and run **3** again (the bastion already created is reused), or clean up from submenu **6 → 1**.
- A batch of several SNOs is reported as successful if **at least one** is ready: check the `ready` summary.

---

## Cleanup (without touching ROSA)

Submenu **6** → cleanup:

| Option | Effect |
|--------|--------|
| 1 | All known clusters + bastion + SNO resources listed in `sno.env` |
| 2 | Only the chosen OpenShift cluster |
| 3 | Bastion only |

With option **1**:

- in a **reused VPC** (ROSA) the VPC, IGW, NAT and route tables are kept; only the subnets created for SNO are removed;
- Route 53 zones created by the script are deleted; a **zone you delegated** is kept and only the SNO cluster records are removed;
- if destroying a cluster fails, the bastion, network and `sno.env` are **kept**; if any resource remains, `sno.env` and the key are kept too;
- if the bastion has already been removed and no instance of the cluster is left, the cleanup goes on: check the console for orphaned load balancers or IAM roles.

> [!WARNING]
> `metadata.json`, required by `openshift-install destroy`, lives on the **bastion**. Do not use option **3** while clusters still exist.

In an `sno.env` created by previous versions, a private zone with a domain other than `sno.internal` is kept: delete it by hand.

---

## Optional CLI (automation, not required by the menu)

```bash
# Unattended deployment (same flow as menu 3)
export SNO_UNATTENDED=yes SNO_DEPLOY_COUNT=2 OPENSHIFT_VERSION=4.22.12 \
  SNO_DEPLOY_PARALLEL=yes SNO_DEPLOY_PARALLEL_MAX=2
./rosa_hcp.sh sno-deploy

# Credentials from the bastion
./rosa_hcp.sh sno-sync-credentials

# Wait for the kubeconfig
./rosa_hcp.sh sno-wait-ready 7200

# Clean up a failed installation (asks for confirmation; refuses a Ready cluster)
./rosa_hcp.sh sno-clear-failed <cluster>

# Reinstall a single cluster
./rosa_hcp.sh sno-deploy-one <cluster>
```

> [!CAUTION]
> `sno-deploy-one` forces a redeployment: if the cluster metadata exists on the bastion, the cluster is **destroyed and recreated**, even if it is **Ready**.

---

## Quick troubleshooting

| Symptom | Menu / CLI action |
|---------|-------------------|
| Installation failed halfway | **8**, only on the **failed** cluster (explicit choice) |
| Master up but no kubeconfig on the laptop | `./rosa_hcp.sh sno-sync-credentials` |
| Bastion SSH timeout during the installation | Run **3** again; logs in `*.install.log` |
| SNO API reachable only from the VPC | Expected: use the bastion or the hub network |

---

## Related documentation

| Document | Content |
|----------|---------|
| [README.md](README.md) | ROSA HCP fast deploy, AWS/ROSA prerequisites |
| [README-HUB-Spoke.md](README-HUB-Spoke.md) | LAB **menu 6** — ROSA hub + N SNO in a single wizard |
