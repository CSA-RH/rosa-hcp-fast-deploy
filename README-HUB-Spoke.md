# rosa_hcp.sh — LAB Hub / Spoke (menu 6)

| Field | Value |
|-------|-------|
| **Script** | `rosa_hcp.sh` |
| **Version** | **v1.29.0** (`SCRIPT_VERSION` at top of script) |
| **State directory** | the script folder (`pull-secret.json`, `hub-n-sno-lab.env`, `lab-access-*.txt`, spoke kubeconfigs) |
| **Menu** | Main menu **6** (create LAB); LAB cleanup only from **Tools → 9** |
| **Related scenario** | Existing ROSA + additional SNOs in its VPC → [README-SNO-ROSA-VPC.md](README-SNO-ROSA-VPC.md) (**menu 7**) |

> Some prompts and messages of the script are in Italian. This document quotes them as they appear and adds the English meaning.

---

## Main menu (`rosa_hcp.sh`)

| Option | What it does |
|--------|--------------|
| **1** | Public ROSA HCP, Single-AZ |
| **2** | ROSA HCP Multi-Zone |
| **3** | Private ROSA HCP + jump host |
| **4** | ROSA HCP Graviton (ARM) |
| **5** | Public ROSA **Classic**, Single-AZ |
| **6** | **LAB** — direct creation of **ROSA hub + N SNO** (cleanup only from **Tools → 9**) |
| **7** | **SNO on AWS** — submenu (network, deploy, cleanup) |
| **8** | TERRAFORM |
| **9** | **TOOLS** — CLIs, delete ROSA/VPC, delete-all, LAB cleanup |
| **x** | Exit |

ROSA, SNO and LAB installations ask for the OpenShift version separately: Enter = default from `rosa list versions`. In the LAB, the hub and the SNOs can run different releases.

### Example — option **6** (create LAB)

After the billing check, with `pull-secret.json` next to the script:

1. Choose **6** → the wizard starts immediately (no LAB submenu).
2. Enter how many SNO spokes (**1–5**) to create in the hub VPC.
3. With more than one spoke, choose parallel or sequential installation and how many installs run at the same time.
4. Confirm with **`[y/N]`**.
5. **Right away** (before `aws configure` and the long installs): OpenShift version of the **hub** and, separately, of the **SNOs**, then the sizing.
6. **Phase 1 (~15 min):** shared VPC, ROSA HCP hub, log in `<hub>.log`.
7. **Phase 2 (~40–50 min per SNO, or per parallel batch):** single bastion, Route 53 `sno.internal`, SNO installations through the bastion.
8. **End:** on-screen summary + file **`lab-access-<hub>.txt`** (ROSA API/console, bastion SSH, spoke kubeconfigs).

Interactive example (output shortened):

```text
Option 6 — LAB: ROSA HCP hub + N SNO (create)

Quanti cluster SNO? [1-5] (Enter=1): 2                  # How many SNO clusters?
Install parallelo sul bastion? [Y/n] (Enter=si):        # Install in parallel on the bastion?
Quanti install simultanei? [1-2] (Enter=2):             # How many installs at the same time?

  Phase 1: ROSA HCP hub (~15 min + install watch)
  Phase 2: 2 SNO in parallelo sul bastion (~40-50 min per batch, max 2)
Proceed? [y/N] y

OpenShift version for ROSA HCP hub: (v1.29.0)
Version [Enter=latest]: 4.19.9
  → ROSA 4.19.9

OpenShift version for SNO spoke: (v1.29.0)
Version [Enter=latest]: 4.22.22
  → SNO 4.22.22 (image arch: x86_64)
...
  >>> Fasi automatiche in corso ...                     # Unattended phases running
```

### Tools (**9**)

| Tools option | Use |
|--------------|-----|
| **1** | Install/update CLIs |
| **2–4** | Check AWS resources, regions, ROSA versions |
| **5** | Create a public Single-AZ VPC |
| **6** | Delete a ROSA cluster |
| **7** | Delete a VPC |
| **8** | **Delete ALL** (cascade: SNO/LAB + ROSA + VPCs) — also CLI `delete-all --yes` |
| **9** | **LAB cleanup**, partial or full |

---

## Validation performed

| Check | Result |
|-------|--------|
| `bash -n rosa_hcp.sh` | OK |
| LAB creation, resume and deletion against a simulated cloud (offline) | OK |
| **End-to-end AWS deployment** (ROSA + N×SNO, 15–50 min per cluster) | **Not performed** — it needs an account, quota and hours; verify it in your own account |

The behavior on AWS still has to be confirmed with a real create + cleanup round on a test account.

---

## Goal: three lab models

| Model | What you want | How to get it from the menu today |
|-------|---------------|-----------------------------------|
| **1 — SNO only** | One or more SNO clusters in the same VPC | Menu **7** (SNO) |
| **2 — ROSA only** | One or more ROSA HCP clusters in the same VPC | Menu **1–4** / **5** + VPC reuse |
| **3 — Mixed ROSA + SNO** | ROSA hub + N SNO spokes, private network ready for ACM/MCE | Menu **6** (LAB) |

---

## 1) One or more **SNO** clusters (without ROSA)

Main menu → **7 — SNO on AWS**

| SNO option | Use |
|------------|-----|
| **1** | Prerequisites (CLIs, AWS, `pull-secret.json` in this directory) |
| **2** | **Define SNO Network:** new VPC or reuse an existing one (e.g. ROSA) — dedicated `/24` subnets recommended |
| **3** | Deploy SNO through the bastion (~40–50 min) — private DNS, bastion EIP, credentials in `${CLUSTER_NAME}/auth/` |
| **4** | **Another SNO** on the same bastion (same VPC, new cluster name) |
| **5** | Cluster information |
| **6** | **Cleanup**: **full** / **cluster only** / **bastion only** |
| **7–8** | Troubleshoot / retry a failed installation |
| **9** | Second ingress (additional router) |

**State:** `sno.env` (one "current" configuration for the standalone flow).

**Several SNOs in the same VPC:** option **2** → adopt the VPC → **subnet strategy 2** (dedicated pair); then **3** for the first one, **4** for the others.

**SNO hub + N SNO spokes (SNO only, without ROSA):** there is no dedicated LAB entry yet; build it with **7 → 2 → 3/4** in the same VPC and clean it up partially from **7 → 6**.

---

## 2) One or more **ROSA HCP** clusters

Main menu (after the ROSA billing check):

| Option | Type |
|--------|------|
| **1** | Public ROSA HCP, Single-AZ |
| **2** | Multi-Zone |
| **3** | Private + jump host |
| **4** | Graviton (ARM) |
| **5** | Public ROSA **Classic**, Single-AZ |

During VPC creation, if non-default VPCs exist, the script offers to **reuse a VPC** (`Pick_Existing_VPC` + new subnets) — useful to run **several ROSA clusters in the same VPC** at shared cost (Single-AZ options).

**Access:** public ROSA API/console (`rosa describe cluster`, `rosa create admin`, `oc login`).

**Delete a single ROSA cluster:** menu **9 → 6 — Delete a specific ROSA cluster** (HCP only; it preserves a VPC shared with other clusters or instances).

---

## 3) **Mixed ROSA + SNO** environment (hub/spoke / ACM testing)

Main menu → **6 — LAB: ROSA HCP hub + N SNO** → starts the **creation** immediately (1–5 spokes, optional ROSA/SNO versions). **No submenu.**

| Action | Where |
|--------|-------|
| **Create LAB** | Menu **6** — **1 ROSA HCP hub** + **N SNO** in the **same VPC**, single bastion, Route 53 `sno.internal`, automatic security group/DNS wiring on :6443. |
| **LAB cleanup** | Only from **Tools → 9** (full or partial, see below) |

**LAB file:** `hub-n-sno-lab.env` (hub, VPC, spokes, bastion, DNS zones, subnets per spoke).

**When the creation ends:** access summary (ROSA hub API/console, bastion SSH, spoke kubeconfigs) and file **`lab-access-<hub>.txt`** in the script directory.

### If the creation stops

The phase stops at the **first failed step**, with a message that names it. Resources already created stay in AWS.

| When | What to do |
|------|------------|
| During the **hub** installation | `hub-n-sno-lab.env` **has not been written yet**: the LAB cannot be resumed. Remove the leftovers by hand (`rosa list clusters`, roles whose prefix is the hub name, the VPC with **Tools → 7**). If `rosa create cluster` fails, see [README.md — If an installation fails](README.md#if-an-installation-fails) |
| After the hub (DNS, bastion, spokes) | Run menu **6** again and resume the LAB |

### Menu 6 when a LAB already exists

| LAB state | What happens |
|-----------|--------------|
| **Complete** (hub `ready`, all spokes ready) | Nothing changes; the access summary is printed again |
| **Incomplete**, hub `ready` | Asks `Riprendere solo bastion e spoke mancanti? [y/N]` ("Resume only the bastion and the missing spokes?", default **N**). Ready spokes are not touched and subnets already created are reused. Spoke already running on the bastion: only recorded. Partial installation: asks whether to reinstall (this destroys the leftovers). Installation in progress or state that cannot be verified: skipped |
| New LAB (or answer `N` above) | Asks `Avviare un NUOVO lab? ... [y/N]` ("Start a NEW lab?", default **N**). With `y` it saves a copy `hub-n-sno-lab.env.bak-<date>`; **the resources of the previous LAB stay in AWS** |

### ACM / ACS — is `m7i.xlarge` enough?

| Use | ROSA hub (workers) | SNO spoke |
|-----|--------------------|-----------|
| **Demo**: import 1–2 spokes, few operators | `m7i.xlarge` (script default) | `r6i.xlarge` (script default, 4 vCPU / 32 GiB) |
| Stable **ACM/MCE** (policies, hive, more CRs) | **`m7i.2xlarge`** or **`m7i.4xlarge`** | `r6i.xlarge` / `m6i.2xlarge` / `m7i.2xlarge` |
| Heavy **ACS Central** on the same hub | prefer **`r7i.2xlarge`** or larger workers; use a dedicated cluster in production | separate spokes |

The ROSA HCP control plane is managed by Red Hat; ACM/ACS constraints mainly affect the **hub workers** where you install MCE/ACM (and optionally ACS Central). For the LAB, menu **6** asks for the ROSA worker and SNO master instance types **before** the long phases (Enter = default).

## LAB cleanup (**Tools → 9**)

| Choice | Effect |
|--------|--------|
| 1 Full | Spokes, then bastion, then hub and VPC (confirm with `y` at `[y/N]`). If a spoke cannot be destroyed, **it stops**: bastion, hub and LAB env file are kept |
| 2 ROSA hub only | The VPC is **always kept**; hub subnets without instances are removed |
| 3 One SNO | The chosen spoke (1..N) |
| 4 Bastion only | Only if no spoke is left in the VPC |
| 5 All SNOs | Hub and bastion are kept |

Deletion rules:

- A spoke is destroyed with `openshift-install`, using the metadata on the bastion. If the destroy fails, or an installation is in progress, metadata, instances and subnets are **kept**.
- Hub roles and network are touched only if `rosa delete cluster` is accepted and the uninstall is confirmed.
- The VPC is deleted only if no ROSA cluster uses it and it hosts no instances.

**After a full cleanup:** the public Route 53 zone `sno.internal` created by the LAB remains (check the private one too). If `sno.env` is still there, menu **7 → 6 → 1** removes the leftovers and the zones created by the LAB.

---

## Quick choice

```
                    ┌─────────────────────────────────────┐
                    │     Do you want ROSA in the lab?    │
                    └─────────────────┬───────────────────┘
                          yes         │          no
                           ▼          │           ▼
              Menu 6 (ROSA + N SNO)   │    Menu 7 (SNO only)
              direct wizard           │    2 → 3, then 4 for more
                                      │
              Only more ROSA? ────────┼──► Menu 1/3/4/5 + VPC reuse
              Only more SNOs in a ROSA VPC? ──► Menu 7 → 2 (ROSA VPC), then 3/4
```

---

## Prerequisites to install one or more **SNO** clusters

Quick check: menu **7 → 1** (`sno_check_prerequisites`). Details below.

### Mandatory (laptop / AWS account)

| Requirement | Detail |
|-------------|--------|
| **Bash ≥ 4.4** | Required to run `rosa_hcp.sh` on the **laptop** (associative arrays, name references, VPC cleanup/`delete-all`). Check: `bash --version`. **macOS:** `/bin/bash` is **3.2** → `brew install bash`, then `/opt/homebrew/bin/bash ./rosa_hcp.sh` (Intel: `/usr/local/bin/bash ./rosa_hcp.sh`). Linux/WSL: `/bin/bash` is usually fine (check the version). See also [README.md — Script prerequisites](README.md). |
| **`pull-secret.json`** | **Red Hat pull secret** file **next to the script**. Download it from [console.redhat.com – pull secret](https://console.redhat.com/openshift/install/pull-secret). It must be **valid JSON**; it is uploaded to the bastion at every deployment. **Without this file**, SNO option **3** and the LAB (**6**) do not start. |
| **AWS CLI** | Installed and working; `aws sts get-caller-identity` without errors. Consistent region (e.g. `us-east-2`) set with `aws configure`. |
| **`jq`** | Used to validate the pull secret and for other operations. |
| **IAM permissions** | Create/manage VPC, subnets, EC2, EIP, security groups, Route 53, SSH keys, NAT/IGW (new VPC path), or adopt an existing VPC. |

Optional on the laptop (useful after the deployment): **`oc`**; **`openshift-install`** (the IPI installation runs on the **bastion**, where the script installs it).

### Network and state — what you create **before** the cluster (menu **7 → 2**)

The pull secret is not enough: you need an **`sno.env`** file generated by option **2 — Network**.

| Path | What you get in `sno.env` |
|------|---------------------------|
| **New VPC** (option 2 → 1) | VPC `10.0.0.0/16`, public/private subnets, NAT, IGW, public/private **hosted zones** (`BASE_DOMAIN`, default `sno.internal`), subnet and zone IDs. |
| **Existing VPC** (option 2 → 2) | VPC adoption (e.g. shared with ROSA): ROSA-tagged subnets **or** a new dedicated **`/24`** pair (`SNO_CREATED_SUBNETS=yes`). Private Route 53 zone associated with the VPC. |

Typical variables required at deployment (**7 → 3**):

- `CLUSTER_NAME`, `AWS_REGION`, `BASE_DOMAIN`
- `VPC_ID`, `PUBLIC_SUBNET_ID`, `PRIVATE_SUBNET_IDS`
- `HOSTED_ZONE_ID` / `PRIVATE_HOSTED_ZONE_ID`
- `SNO_INSTANCE_TYPE` (default `r6i.xlarge`, 4 vCPU / 32 GiB; chosen in option 3)

### Deployment (**7 → 3**) — what the script creates

- EC2 **bastion** in the public subnet + **Elastic IP** + PEM key (`${CLUSTER_NAME}-bastion.pem`, or `hub-n-sno-lab-bastion.pem` for the LAB)
- Upload: `sno.env`, `pull-secret.json`, a copy of `rosa_hcp.sh`
- **openshift-install** on the bastion → IPI cluster, **~40–50 min**
- Download to the laptop: `${SNO_DIR}/${CLUSTER_NAME}/auth/kubeconfig` and `kubeadmin-password`

### Bash on the **bastion** (and why it matters)

During the deployment the script copies `rosa_hcp.sh` to the bastion and runs it there (e.g. `sno-bastion-create-cluster`, IPI installation, LAB spokes). The bastion also needs **Bash 4.4+**, for the same reasons as the laptop.

| Where it runs | What to expect |
|---------------|----------------|
| **EC2 bastion** (typical RHEL / Amazon Linux 2 / AL2023 AMIs) | The script uses Amazon Linux 2023, which ships **Bash 5.x**. If the IPI installation fails immediately with `declare` / associative array errors, check `bash --version` on the bastion (SSH). |
| **macOS laptop** | **Always** `brew install bash` unless Bash ≥ 4.4 is already in your PATH — do not rely on `/bin/bash` 3.2. |
| **Linux / WSL laptop** | Usually no extra step; just check `bash --version`. |

`brew` is not needed on the Linux bastion: the Homebrew requirement applies to the **macOS laptop** from which you run the menu and commands such as `./rosa_hcp.sh delete-all --yes`.

### One or more SNOs

| Scenario | Additional prerequisites |
|----------|--------------------------|
| **1st SNO** | `sno.env` from option **2** + `pull-secret.json` |
| **2nd SNO, same VPC** | Option **2** (dedicated subnets) or **4** (another cluster on the bastion) with a **new** `CLUSTER_NAME`; same `pull-secret.json`. The bastion is reused if already in `sno.env`. |
| **LAB ROSA + N SNO** (menu **6**) | All of the above + **ROSA billing**, `rosa`/`oc` CLIs, **`pull-secret.json`**; ROSA creates the hub VPC, then the spokes get subnets and DNS/security groups automatically. |

### Recommended AWS quota (indicative)

- **SNO**: at least 1× **r6i.xlarge** (master, default, 4 vCPU / 32 GiB), `t3.large` **bastion**, NAT + EIP
- **Per additional spoke**: another `/24` subnet pair + the same master instance type
- Shared VPC: check the **EIP** and **vCPU** limits and the free subnets in the VPC CIDR

### Local files you must not lose

- `pull-secret.json`, `sno.env`, `hub-n-sno-lab.env` (LAB)
- Bastion PEM key, `${CLUSTER_NAME}/auth/` directories (kubeconfig)

Make sure they are excluded from git (`.gitignore`).

### ROSA prerequisites (only if you use ROSA or menu **6**)

- ROSA / OCM account, **billing ID**, `rosa login`, ROSA and `oc` CLIs (menu **9 → 1** or a global installation).

---

## Deleting a shared VPC (ROSA + SNO)

**Do not start with Tools → 7 (Delete VPC)** while SNOs, a LAB or a bastion are still in the VPC: after the `[y/N]` confirmation it deletes the selected VPC **even if it is in use**, including its instances.

Recommended order:

1. **Tools → 9** — partial or full LAB cleanup (standalone SNO: **7 → 6**)
2. **Tools → 6** — delete the ROSA HCP cluster if it is still registered. The VPC is kept as long as another ROSA cluster uses it or it hosts instances
3. **Tools → 7** — delete the VPC, if it is still there. Only the endpoints and Elastic IPs of the selected VPC are deleted

Alternatively, **Tools → 8 — Delete EVERYTHING** (`[y/N]` confirmation, or CLI `./rosa_hcp.sh delete-all --yes`):

1. SNO/LAB (`hub-n-sno-lab.env`, `sno.env`). If this fails **it stops**: ROSA and VPCs are not touched and the state files are kept
2. All ROSA **HCP** clusters. If a delete is refused or the uninstall is not confirmed, that cluster keeps its roles, OIDC provider, jump host and VPC
3. **Every non-default VPC** in the region that no ROSA cluster uses, **with everything it contains**, including resources not created by the script

If anything is left, the command ends with an error. Details: [README.md — Delete EVERYTHING](README.md#delete-everything).

---

## Known limitations

- **Menu 6** currently implements **ROSA hub + N SNO**, not an automated "SNO hub + N SNO".
- Several **ROSA** clusters in the same VPC: supported through VPC reuse; there is no LAB wizard equivalent to menu 6.
- The functional ACM/import test has to be done after the deployment in your account (API reachability from the hub workers).
- Errors on the master security group rules are ignored: a spoke can be reported ready but be unreachable from the hub.
- If the hub installation stops, the LAB state is not saved (manual cleanup).
- The full cleanup does not remove the public `sno.internal` zone.

---

## Related documentation

| Document | Content |
|----------|---------|
| [README.md](README.md) | ROSA HCP fast deploy, prerequisites, main menu |
| [README-SNO-ROSA-VPC.md](README-SNO-ROSA-VPC.md) | SNO in the VPC of an **already installed** ROSA cluster (**menu 7**) |

---

## Author

Gianfranco Mollo — `rosa_hcp.sh` v1.29.0 (ROSA HCP & SNO on AWS unified menu).
