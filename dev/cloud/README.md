# Cloud scaling benchmark (Lightsail)

Needs: aws CLI v2, `aws configure` by the owner with an IAM user limited to Lightsail, a budget alarm, a Lightsail
instance quota of about 50 in the region, docker, jq, python3. Nothing secret is in here: keys and state live in
`~/.cache/yo-cloud/<run>/`. Add `DRY_RUN=1` to any command to print its aws/ssh calls without running them.

1. `dev/cloud/build.sh` builds yo-hub and rawload for Ubuntu 24.04. Then `dev/cloud/cost.sh 40 10 1` gives the estimate for the owner's go.
2. `dev/cloud/up.sh 40 10 [region] [bundle]` creates the hosts, starts the mesh and prints the run id.
3. `dev/cloud/bench.sh RUN [1,2,4,8,16,32,40]` runs the scaling steps and writes `results.md` and `results.jsonl`.
4. `dev/cloud/down.sh RUN` (or `--all`) is mandatory: stopped instances still bill. The `shutdown -h +120` dead-man switch only stops the CPUs.
