# AWS ROSA with hosted control planes (HCP) fast deploy

| | |
|---|---|
| **Script** | `rosa_hcp.sh` |
| **Version** | **v1.29.0** (`SCRIPT_VERSION` at top of script) |
| **Related docs** | [README-SNO-ROSA-VPC.md](README-SNO-ROSA-VPC.md) (menu **7**, SNO in existing ROSA VPC) · [README-HUB-Spoke.md](README-HUB-Spoke.md) (menu **6**, hub + N SNO LAB) |

A long time ago in a galaxy far, far away from ... our Terraform provider, I decided to create a mechanism to automate the deployment of one or more **AWS ROSA with hosted control planes (HCP)** cluster including its associated VPC.

This shell script is not intended to replace the [Red Hat official documentation](https://docs.redhat.com/en/documentation/red_hat_openshift_service_on_aws/4/html-single/install_clusters/index#rosa-hcp-sts-creating-a-cluster-quickly), but rather to practice installing your own test environments in such a short time: the entire process to install/delete a ROSA cluster and all its resources will take approximately 15 minutes. <br /> 

Depending on your needs, you can easily create/delete a:

- ROSA Public Cluster, Single AZ
- ROSA Public Cluster, Multi Zone
- ROSA Private Cluster, Single AZ, with bastion host
- ROSA Public Cluster, Single AZ, with AWS Graviton (ARM CPU)
- ROSA Classic, Single AZ
- LAB: ROSA HCP hub + N SNO
- SNO on AWS (new VPC or an existing ROSA VPC)
- TERRAFORM ROSA Public Cluster, Multi Zone

We have also added some "tools" to help you manage your CLI installation and AWS environment.

The initial setup includes the installation and configuration of the
   - Virtual Private Cloud (VPC), including Subnets, IGW, NGW, Routes, etc.
   - Account and Operator roles and policies
- [OCM role](https://docs.redhat.com/en/documentation/red_hat_openshift_service_on_aws/4/html/prepare_your_environment/rosa-hcp-prepare-iam-roles-resources#rosa-sts-about-ocm-role_prepare-role-resources): created with `rosa create ocm-role --no-console` (minimum permissions, CLI/Terraform only, no OCM web console)
- The `user-role` is not created by the script: link it beforehand if you use the OCM console (`rosa list ocm-role` / `rosa list user-role` in the Tools menu)
   - OIDC identity provider configuration



# Script prerequisites
- An AWS account with the required AWS service quotas: minimum **32 vCPUs** per region for Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) EC2 instances (the AWS default is 5, which is insufficient). Full quota table: [Required AWS service quotas](https://docs.redhat.com/en/documentation/red_hat_openshift_service_on_aws/4/html-single/prepare_your_environment/index#rosa-sts-required-aws-service-quotas).
- Your AWS Access Key and your AWS Secret Access Key
- **Bash 4.4 or newer** to run `rosa_hcp.sh` (associative arrays, name references and other features). Check with `bash --version`.
- ROSA CLI and AWS CLI already installed and updated (the script will help automate this part too)

> [!IMPORTANT]
> **Systems where the default `bash` is too old** (most notably **macOS**: `/bin/bash` is still **3.2**) must use a newer Bash before running the script:
>
> 1. Install: `brew install bash` (see [Homebrew bash formula](https://formulae.brew.sh/formula/bash)).
> 2. Run the script with that interpreter, for example:
>    - Apple Silicon: `/opt/homebrew/bin/bash ./rosa_hcp.sh`
>    - Intel Mac: `/usr/local/bin/bash ./rosa_hcp.sh`
>
> If Homebrew Bash is on your `PATH` and is the default for `bash`, `./rosa_hcp.sh` is enough — the script also tries to `exec` Homebrew Bash automatically when it detects Bash &lt; 4.
>
> **Linux** (Fedora, RHEL, Ubuntu, etc.) and **WSL2** usually ship Bash 4.4 or 5.x as `/bin/bash`; confirm with `bash --version`. No `brew install bash` is required there unless your distro explicitly ships Bash 3.x (rare).

> [!NOTE]
> Before running the script, log in to Red Hat OCM. If no browser is available use `rosa login --use-device-code`; otherwise use `rosa login --use-auth-code`. An offline token can alternatively be retrieved from [console.redhat.com/openshift/token/rosa](https://console.redhat.com/openshift/token/rosa).

> [!IMPORTANT]
> Enable the ROSA service in the AWS Console and link the AWS and Red Hat accounts by following this procedure:
Sign in to your AWS account, from to the AWS Console look for the “Red Hat OpenShift Service on AWS (ROSA)” and click the “Get started” button (1), then locate and enable the “ROSA with HCP” service (2);
ensure Service Quotas meet the requirements and Elastic Load Balancing (ELB) service-linked role already exists (3); click the “Continue to Red Hat” button (4); complete the connection by clicking the “Connect accounts” button (5).

![image](https://github.com/CSA-RH/aws-rosa-cluster-with-hosted-control-planes/assets/148223511/7852a5bf-2b31-4673-8f58-1efd841a7b8d)

Once done your AWS and Red Hat account are linked and you can start witht the installation process.

# Create your ROSA cluster
1. Clone this repo
```
$ git clone https://github.com/CSA-RH/rosa-hcp-fast-deploy

```
2. Go to path:
```
$ cd rosa-hcp-fast-deploy/
```

3. Add execution permissions
```
$ chmod +x rosa_hcp.sh 
```

4. Run the script and then make your choise
```
$ ./rosa_hcp.sh 
```
<img width="474" height="407" alt="image" src="https://github.com/user-attachments/assets/0506e7d9-5e16-4d17-a497-20727e9a96eb" />


Menu options **1–6** ask you to enter or confirm your AWS access keys.<br /> 
In the following example you can see the installation of a Public ROSA cluster, which corresponds to option "**1) Create Public ROSA (Single-AZ)**" (output shortened, IDs are examples):

```
Example:
Option 1 Picked - Installing a Public ROSA (Single-AZ)
AWS Access Key ID [****************QX5V]: 
AWS Secret Access Key [****************eh4c]: 
Default region name [us-east-2]: 
Default output format [json]:
#
# Start installing ROSA cluster gm-2611270900 in a Single-AZ ...
...
VPC_ID_VALUE (from subnet):  vpc-0f719fd7e4ae99c40
Public Subnet:  subnet-074ab3b7b01a59a99
Private Subnet:  subnet-04fff1d5c1917d7e3
VPC creation ... done! 
# Creating OCM role ...
# Going to create account and operator roles ...
Creating ROSA cluster 
...
```
> [!NOTE]
> When creating a cluster from menu options **1–6**, the **aws configure** command is called first:
> please make sure you have both the **AWS Access Key** and the **AWS Secret Access Key** at hand to be able to start the process.

The AWS CLI will now remember your inputs, no further action is required until the ROSA **HCP** cluster installation is complete.

# Delete your cluster
Once done, feel free to destroy your ROSA cluster by starting the same shell script, then choose option "**9)  TOOLS Menu**", then select option "**6)  Delete a specific ROSA cluster**". 
Simply copy and paste the cluster name from the list and then hit **ENTER**.

> [!IMPORTANT]
> Tools → 6 lists **HCP clusters only**. For ROSA Classic see [Delete a ROSA Classic cluster](#delete-a-rosa-classic-cluster).

<img width="469" height="419" alt="image" src="https://github.com/user-attachments/assets/0ea8748f-ecfd-484e-8e7e-5147ffb0462f" />



The script then:

1. removes the jump host and its key pair (private clusters only);
2. runs `rosa delete cluster` and waits for the uninstall to finish;
3. deletes the operator roles, the OIDC provider and the account roles;
4. handles the VPC, only after the uninstall (the cluster needs its NAT GW to uninstall):
   - if **another ROSA cluster or any running or stopped instance** (for example an SNO) is in the VPC, or this cannot be verified, the VPC, IGW, NAT GW and route tables are **kept**; only the cluster's own empty subnets and its security groups are removed. This check can take about 2 minutes;
   - otherwise the VPC is deleted with its network resources. "deleted" is printed only after the script has verified it; if something is left, retry with **Tools → 7**.

If `rosa delete cluster` or the uninstall watch fails, the script exits without touching roles or VPC (the jump host of a private cluster is already gone).

Not removed: the **OCM role** and the **OIDC configuration** (see [What is left behind](#what-is-left-behind)).

It takes approximately 15 minutes to delete your cluster, including its VPC, IAM roles and OIDC provider.<br />

#### Reusing an existing VPC (second cluster in the same VPC)
If the script finds an existing VPC in the target region, it asks whether to reuse it instead of creating a new one (Single-AZ installations; Multi-Zone always creates a new VPC). The VPC needs subnets tagged for load balancers and two free `/24` ranges in `10.0.x.0`. When you reuse a VPC the script:
- reuses the existing OCM role of the account/organization (it does not create another one);
- creates **dedicated public and private subnets** for the new cluster, tagged with `kubernetes.io/role/elb` and `kubernetes.io/role/internal-elb`, and associates them with the route tables of the VPC (so the existing IGW and NAT GW are shared).

> [!WARNING]
> Installing more than one ROSA cluster in the same VPC is supported by Red Hat for customer-created VPCs, but it is **not recommended**: there is no strict network isolation between the clusters, VPC and OpenShift networking must be designed carefully (non-overlapping CIDRs, dedicated subnets and discovery tags per cluster, otherwise load balancers may pick the wrong subnets), and IGW, NAT GW and route tables become a shared dependency. The general recommendation is **one VPC per cluster**. See [Are multiple ROSA clusters in a single VPC supported?](https://access.redhat.com/solutions/6980058).

When you delete a cluster that shares its VPC, the script only removes the subnets of that cluster. The IGW, NAT GW, route tables and the VPC are kept until nothing else uses the VPC (a subnet hosting instances or a NAT GW still in use is kept as well).

#### If an installation fails

| What failed | What the script does |
|---|---|
| `rosa create cluster` or the OIDC configuration (options 1–5 and the LAB hub) | Checks `rosa list clusters`. If the cluster is registered, or the list fails, **nothing is removed**. Otherwise it deletes the roles and the OIDC provider; in a **reused VPC** it removes only the two subnets it created, a **new VPC** is deleted only if nothing else uses it. The script then exits |
| Network or IAM role creation (before the cluster) | Stops. **The resources already created stay in AWS.** Option 2 returns to the menu with a message, the LAB (6) returns with an error, options 1 and 3–5 exit |
| Following the install log, after the cluster was created | The cluster is left in place; check it with `rosa describe cluster -c <name>` |

To remove leftovers: `rosa delete operator-roles --prefix <name> -m auto`, `rosa delete account-roles --prefix <name> -m auto`, then **Tools → 7** for the VPC.

If reusing an existing VPC fails (for example the new subnets cannot be created), the script goes on and **creates a new VPC**.

# Terraform
It is possible to create/destroy a ROSA cluster by using a Terraform template configured with the default options. <br />
The default ROSA version is the `openshift_version` variable in **terraform-cluster/variables.tf**; change it there if needed.<br />
More information is available here: [Creating a default ROSA cluster using Terraform](https://docs.redhat.com/en/documentation/red_hat_openshift_service_on_aws/4/html-single/install_clusters/index#rosa-hcp-creating-a-cluster-quickly-terraform).<br />

**Before you start**
- Install `terraform` yourself: the automatic installation in the script does not work on most platforms.
- Export your token and launch the script **from the folder that contains `terraform-cluster/`**:
  ```bash
  export RHCS_TOKEN="<your offline OCM token>"
  ./rosa_hcp.sh
  ```
- The region comes from `variables.tf` (`aws_region`, default `us-east-2`), not from `aws configure`.

**Create** — menu **8 → 1**. When the script asks for the token, **paste it again**: pressing Enter replaces `RHCS_TOKEN` with an empty value. `terraform apply` then asks for `create_vpc` and `private_cluster`, and for a final `yes`. Without `cluster_name` the cluster is named `tf-rosa-<random>`. With `create_vpc=false`, set `aws_subnet_ids` in `variables.tf` first.

**Verify and access** — no admin user is created: `rosa list clusters`, then `rosa create admin --cluster=<name>`.

**Delete** — menu **8 → 2**, with `RHCS_TOKEN` exported (the destroy does not ask for it). Give the **same answers** for `create_vpc` and `private_cluster`.

> [!WARNING]
> - The state is local (`terraform-cluster/terraform.tfstate`). **If you lose it you cannot destroy the cluster with Terraform.**
> - If `apply` or `destroy` fails, the script exits; fix the error and run it again.
> - **Delete EVERYTHING** also deletes clusters created with Terraform, leaving the state out of date.

> [!NOTE]
> All ROSA clusters created with Terraform must be destroyed using Terraform. 
> Please use option "**8) Terraform Menu**" in such cases.

<img width="464" alt="image" src="https://github.com/user-attachments/assets/eb564e24-d155-4f95-8194-bfc181991cb1">

#### Log File 
During the implementation phase a LOG file named `<cluster>.log` is created **in the folder you launch the script from** (SNO and LAB files are stored next to the script), so you can follow all the intermediate steps. When a cluster is deleted its log is moved to `/tmp`.<br />
After a successful deployment a **cluster-admin** account is added to your cluster whose password will be recorded in the LOG file, feel free to change this to fit your security needs. See 'rosa create idp --help' for more information. 

# Resource lifecycle

| Resource | Create | Verify and access | Delete | State to keep |
|---|---|---|---|---|
| ROSA HCP | Menu **1–4** | `rosa list clusters`, `rosa describe cluster -c <name>`; admin password in `<name>.log` | **Tools → 6** | `<name>.log`; `<name>_KEY` (private) |
| ROSA Classic | Menu **5** | Same as HCP | Manual, see below | `<name>.log` |
| LAB (HCP hub + N SNO) | Menu **6** | `lab-access-<hub>.txt` | **Tools → 9** | `hub-n-sno-lab.env`, bastion `.pem` |
| SNO | Menu **7 → 2**, then **3** | Menu **7 → 5** | Menu **7 → 6** | `sno.env*`, bastion `.pem`, `<cluster>/auth/`; `metadata.json` on the bastion |
| Terraform ROSA | Menu **8 → 1** | `rosa describe cluster -c <name>` | Menu **8 → 2** | `terraform-cluster/terraform.tfstate` |

For a private cluster (option 3), connect with the `ssh -i <name>_KEY …` tunnel command printed at the end of the installation (also in the log).

Details: LAB in [README-HUB-Spoke.md](README-HUB-Spoke.md), SNO in [README-SNO-ROSA-VPC.md](README-SNO-ROSA-VPC.md), Terraform in [Terraform](#terraform).

## Delete a ROSA Classic cluster

```bash
rosa describe cluster -c <name>      # note the OIDC endpoint ID and the subnets
rosa delete cluster -c <name> --yes
rosa logs uninstall -c <name> --watch
# only after the uninstall has completed:
rosa delete operator-roles --prefix <name> -m auto
rosa delete oidc-provider --oidc-config-id <id> -m auto
rosa delete account-roles --prefix <name> -m auto
```

Then delete the VPC with **Tools → 7**.

## Delete a single VPC (Tools → 7)

The script shows what is running in the VPC and asks `Continue VPC delete? [y/N]`. If you answer `y`, it deletes the selected VPC **even if it is in use**, including its instances. Check that no cluster or SNO still needs it.

## Delete EVERYTHING

**Tools → 8**, or from the command line:

```bash
./rosa_hcp.sh delete-all          # asks for confirmation
./rosa_hcp.sh delete-all --yes    # no confirmation
```

> [!CAUTION]
> This is irreversible. It deletes **every non-default VPC in the configured region that no ROSA cluster uses**, with everything inside it, including instances and load balancers that this script did not create.

Order:
1. LAB and SNO (from `hub-n-sno-lab.env` and `sno.env`). **If this fails, the script stops**: ROSA clusters and VPCs are not touched and the state files are kept.
2. Every ROSA **HCP** cluster that is not already uninstalling. If a delete is refused or the uninstall is not confirmed, that cluster keeps its roles, OIDC provider, jump host and VPC; the others are processed.
3. VPCs. A VPC used by any ROSA cluster (Classic, failed or uninstalling), or that cannot be verified, is kept.

If anything is left, the command ends with an error. Fix the cause and run it again. The log is `delete-all-<timestamp>.log`, next to the script.

## What is left behind

| Resource | How to check and remove |
|---|---|
| ROSA Classic clusters | `rosa list clusters`, then the manual procedure above |
| OCM role | Shared by the whole account/organization: `rosa list ocm-role` |
| OIDC configuration | `rosa list oidc-config`, `rosa delete oidc-config --oidc-config-id <id> -m auto` |
| Route 53 zones of a LAB | After Tools → 9 → 1 the public `sno.internal` zone remains (see the LAB README) |
| Load balancers or IAM roles of an SNO whose bastion was already removed | Check the AWS console |

After any deletion, verify with `rosa list clusters` and **Tools → 2**.


# Notes around resources, deployment, etc.
ROSA clusters can be deployed in several flavors (e.g. Public, PrivateLink, Single-AZ, Multi-Zone), the number and type of resources created by this script will vary depending on what you choose. Here is an on overview of the [default cluster specifications](https://docs.redhat.com/en/documentation/red_hat_openshift_service_on_aws/4/html-single/install_clusters/index#rosa-sts-overview-of-the-default-cluster-specifications_rosa-hcp-sts-creating-a-cluster-quickly)

In the case of Option 3 (HCP PrivateLink in Single-AZ with Jump Host), a public subnet is included to allow egress via IGW+NGW and enable creation of a jump host to allow access to the cluster's private network via SSH. Also [an additional SG](https://docs.redhat.com/en/documentation/red_hat_openshift_service_on_aws/4/html-single/install_clusters/index#rosa-hcp-aws-private-security-groups_rosa-hcp-aws-private-creating-cluster) will be created and attached to the PrivateLink endpoint to grant the necessary access to any entities outside of the VPC (eg. VPC peering, TGW). If you are using a firewall to control egress traffic, you must configure your firewall to grant access to the domain and port combinations [here](https://docs.redhat.com/en/documentation/red_hat_openshift_service_on_aws/4/html-single/prepare_your_environment/index#rosa-hcp-firewall-prerequisites_rosa-hcp-prereqs)
> [!NOTE]
> While ROSA control planes are always highly available, customer's worker node machinepools are scoped to single-AZs (subnets) only, they do not distribute automatically across AZs. If you want to have workers in
> three different AZs, the script will create three machinepools for you.
  - 1 NAT GW per AZ
  - 1 Internet GW in just one AZ, to allow the egress (NAT) traffic to the Internet
  - Enable DNS hostnames
  - Enable DNS resolution
- AWS Region: the aws configure command will ask for the default $AWS_Region which will be used as the target destination during the installation process
- Default ROSA installer role is '$CLUSTER_NAME' prefix
if you choose to deploy your ROSA cluster in North Virginia (us-east-1), then the script will create a minimum of 6 worker nodes. <br />
- Worker nodes:
  - the default instance type based on AWS x86 is "m7i.xlarge" (ROSA default since Q3 2026, previously m5), while the default Arm-based Graviton worker node instance type is "m6g.xlarge". There are different [instance types](https://docs.redhat.com/en/documentation/red_hat_openshift_service_on_aws/4/html-single/introduction_to_rosa/index#rosa-hcp-instance-types), you can change one of the following variables according to your choice.
     - DEF_MACHINE_TYPE="m7i.xlarge"
     - DEF_GRAVITON_MACHINE_TYPE="m6g.xlarge" <br />
  - Single-AZ: 2x worker nodes will be created within the same subnet<br />
  - Multi-Zone: the script asks how many availability zones to use (minimum 2, default all AZs in the region) and creates one machine pool per selected AZ.<br />
  
# Additional tools
From the main menu, click option #9 to access the " ROSA HCP TOOLS Menu ". <br />
Here you will find some specific actions you can take to manage your environment:

<img width="469" height="419" alt="image" src="https://github.com/user-attachments/assets/32b500fa-dceb-4e66-a0f5-7c6679409a8b" />



# Anonymous usage statistics (default ON)

The script sends **anonymous** JSON events to your company collector (menu usage, LAB/SNO/delete outcomes, **ROSA/SNO install attempts and results by flavor/context**, OS/arch, script version, OpenShift version pin). It does **not** send cluster names, VPC IDs, or AWS account data.

- **Default:** enabled (`STATS_ENABLED=yes`). Default collector: `https://forecast.trailcore.app/api/rosa-hcp/stats` (see `STATS_ENDPOINT_DEFAULT` in the script).
- **Opt out:** `STATS_ENABLED=no` in `~/.rosa_hcp_stats.env`, or `touch ~/.rosa_hcp_no_stats`, or set `STATS_ENDPOINT_DEFAULT=""` and do not configure an URL.

**Token (shared secret, not in git):** set on Render for `trailcore-platform-forecast` as `ROSA_HCP_STATS_TOKEN`, and on laptops in `~/.rosa_hcp_stats.env`:

```
STATS_TOKEN=your-shared-secret
```

Optional override: `STATS_ENDPOINT_URL=…` in the same file.

**Dashboard / summary API:** `GET https://forecast.trailcore.app/api/rosa-hcp/stats/summary?days=7` (JSON: menu choices, workflows, `cluster_installs` — ROSA by flavor, SNO by context — plus OS/arch, regions, script versions).

**Self-hosted PHP bundle (legacy):** `./rosa_hcp.sh stats-export-server /path` still writes `collector.php` + `dashboard.html` for air-gapped or alternate hosting.

# SNO on AWS (menu 7)

SNO needs a Red Hat `pull-secret.json` next to the script. Menu **7 → 2** creates the network (**1** new VPC, **2** existing VPC), **7 → 3** deploys through a bastion, **7 → 6** cleans up.

To add **1–N SNO clusters** to an existing ROSA VPC without recreating ROSA, use the interactive menu only (`./rosa_hcp.sh` → **7** → network → deploy). Full step-by-step, including cleanup (same menu flow as the script): **[README-SNO-ROSA-VPC.md](README-SNO-ROSA-VPC.md)**.

# Wrap up
This script will make use of specific commands, options, and variables to successfully install your cluster(s) for you in a few minutes but **feel free to make changes to suit your needs**.
