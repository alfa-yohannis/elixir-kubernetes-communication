# Two-machine Kubernetes cluster for the grace traces

This directory sets up a k3s cluster on two machines and runs the Kubernetes traces of the revised design (`code/k8s`) on it, for RQ18 of the paper. The server runs on the evaluation host, an HP Envy (the Envy below), and the agent on a ThinkPad L13 laptop (the laptop); the two are joined over a 2.4 GHz Wi-Fi hotspot. The traces of RQ11, RQ13 and RQ17 ran on the kind cluster grace2, three containers on the Envy. The traces in `data/k3s_twohost/` come from these scripts, run on 7 December 2026 (session `k3s_20261207_2240`); `data/superseded/k3s_twohost_run1/` holds a first run (see Differences from the kind traces).

Run each step as yourself, from this directory: `code/k8s/multihost` in the repository on the laptop, and the same path under `~/projects/elixir-kubernetes-communication/01_cross_layer_grace_controller` on the Envy (`ENVY_REPO` in `mh.env`). Addresses, interfaces, node names, the ssh login and the k3s version are in `mh.env`; change them for other machines. The hotspot hands out addresses by DHCP, so check them (`ip -br -4 addr` on each machine) before each session. Traces go to `traces/` in this directory, never to `data/`.

## Choice of distribution

| | (a) k3s on the hosts | (b) k3s in Docker, host network | (c) kubeadm |
|---|---|---|---|
| What gets installed | `/usr/local/bin/k3s`, one systemd unit per machine (`k3s`, `k3s-agent`), `/etc/rancher`, `/var/lib/rancher` | the rancher/k3s image and a privileged container with host mounts on each machine | the pkgs.k8s.io apt source; kubeadm, kubelet, kubectl, cri-tools and CNI plugin packages on both machines; control-plane images; a CNI manifest and its images |
| Container runtime | containerd 1.7 inside k3s (`/run/k3s/containerd`, `/var/lib/rancher/k3s/agent/containerd`), separate from Docker's containerd 2.4.2 | containerd inside the k3s container | a CRI runtime on both machines; the Envy's containerd belongs to Docker and has its CRI plugin switched off, so either Docker's `/etc/containerd/config.toml` changes or a second runtime is installed |
| Docker and kind | no interaction at run time | the cluster depends on the Docker daemon; restarting Docker restarts the control plane | changes the configuration of Docker's containerd on the Envy |
| Uninstall | `k3s-uninstall.sh`, `k3s-agent-uninstall.sh`; what they leave is known and `teardown.sh` removes it | removing the container leaves cni0, flannel.1 and the iptables chains in the host namespace; no uninstall script | `kubeadm reset` leaves iptables rules and CNI configuration behind (it says so); packages and the apt source to purge |
| iptables | KUBE-, FLANNEL- and CNI- chains next to Docker's and ufw's; the uninstall script removes only those | the same chains in the same tables | the same, from kube-proxy and the CNI |
| CNI interfaces | cni0, flannel.1, veths; removed on uninstall | the same; left behind | the same; left behind |
| Port 6443 | free on both machines; kind publishes its API server on 127.0.0.1:38595 | the same | the same |
| Pod network over Wi-Fi | flannel VXLAN on UDP 8472, MTU 1450 inside the hotspot's 1500 (1500-byte pings with DF pass) | the same | a CNI to choose and download; flannel would behave as in (a) |
| Swap (the Envy has a 2 GB swap file) | k3s runs the kubelet with fail-swap-on=false | the same | the kubelet refuses swap unless configured for it |
| Control plane compared with kind | upstream 1.30 API server, scheduler and controller manager in one process; embedded etcd, as kind has etcd | as (a) | closest: kind is kubeadm with static control-plane pods |
| Downloads | 116 MB, or 229 MB with the airgap archive | 75.8 MB of image per machine, plus the same image pulls as (a) | several hundred MB (not itemized) |

The recommendation is (a): k3s v1.30.14+k3s2 installed natively, server on the Envy, agent on the laptop. Kubernetes 1.30 is the minor version of the kind runs (kindest/node:v1.30.0, kind v0.23.0). k3s installs one binary and one systemd unit per machine, keeps its own containerd apart from Docker's, and comes with uninstall scripts whose leftovers are known; `teardown.sh` removes those as well. Option (b) changes the same host state as (a), because with the host network the CNI interfaces and iptables chains live in the host's namespace, yet it has no uninstall script and ties the cluster to the Docker daemon. Option (c) would match kind's control plane best, since kind runs kubeadm, but it needs an apt source and packages on both machines, a CRI runtime that Docker does not provide as configured, a separately chosen CNI and swap handling, and `kubeadm reset` leaves iptables rules and CNI files behind.

## Layout

| node | machine | address, interface | k3s role | pods |
|---|---|---|---|---|
| `envy` | HP Envy, i9-11900H, 16 threads, 30 GiB | 192.168.43.209, wlo1 | server: API server, scheduler, controller manager and embedded etcd in one process; kubelet, kube-proxy, flannel; schedulable | one or two application pods |
| `thinkpad` | ThinkPad L13 Yoga Gen 2, i7-1165G7, 8 threads, 15 GiB | 192.168.43.241, wlp0s20f3 | agent: kubelet, kube-proxy, flannel | the coordinator, one or two application pods |

The manifests are the kind ones, unchanged: `code/k8s/rbac.yaml`, `app.yaml` and `operator.yaml`. The StatefulSet `grace` has three replicas spread over hostnames with maxSkew 1, so two pods share one machine and the third runs on the other, as on kind's two workers. `apply_app.sh` gives the coordinator (Deployment `grace-operator`) a preferred node affinity for `thinkpad` with `kubectl patch` and scales CoreDNS to two replicas, the number kubeadm and kind run; the scheduler usually puts one on each node.

The server is schedulable because there are only two machines. On kind the control-plane node is tainted and the two workers carry the pods. Tainting the Envy here would put all four pods on the laptop, and no application traffic would cross the link. As it is, the pods spread over two nodes as on kind, and one of the two also runs the control plane. On kind the pods shared a CPU with the control plane too, since all three nodes ran on the Envy.

The coordinator goes on the laptop so that its calls to the API server and to the pods on the Envy cross the Wi-Fi link, and so that the control-plane delay reaches it. The affinity is a preference, so in the drain runs the required node affinity that `trace_conditions.sh` adds still decides: it keeps the coordinator off grace-0's node, the node the drain empties. (A pod anti-affinity to grace-0, used in a first version, also kept grace-0's replacement off the coordinator's node, and with the drained node cordoned the replacement stayed Pending.) The script's cleanup removes the coordinator's whole affinity, the laptop preference included, so `run_multihost.sh` puts the preference back before each condition.

### What the control-plane delay reaches

On kind, `trace_conditions.sh` put netem on the control-plane container's eth0, which delayed everything the API server sent to both workers, to the coordinator and to kubectl on the host. Here the API server's packets to the Envy's own kubelet and pods never leave the machine, so the delay can only sit on the Envy's Wi-Fi interface. `grace-netem` (step 10) puts a prio qdisc on wlo1, netem in its fourth band, and a u32 filter that sends only packets from source port 6443 to 192.168.43.241 into that band. The qdisc exists only while a delay is on.

Delayed, as on kind:

- replies and watch events to the coordinator (lists, gets, evictions)
- replies to the laptop's kubelet, kube-proxy and flannel, which reach the server through the k3s agent's load balancer on 127.0.0.1:6444
- replies to kubectl in the trace scripts: the template change that starts the rollout, `kubectl drain`, `kubectl exec` for rpc and the live-worker counts, and the `kubectl_ms` samples
- the API server's connections to the laptop's kubelet for exec and logs, because k3s routes them through a tunnel that the agent opens to port 6443 (egress selector mode `agent`, the default)
- replies to libcluster's queries from application pods on the laptop, which leave the laptop with its address

Not delayed:

- the API server's traffic to the Envy's own kubelet, kube-proxy, flannel and pods (loopback and cni0); on kind both workers' kubelets got the delay
- the scheduler, controller manager and etcd, as on kind
- requests from the laptop to the API server; on kind, too, netem delayed only what the control plane sent
- pod traffic between the machines (VXLAN on UDP 8472): Erlang distribution, handoffs, the coordinator's /probe calls
- ssh, hence the observer tunnel and the clock samples

So the delay reaches one of the two pod nodes: pods on the Envy learn of their deletion without it. For the two runs with DRAIN_DURING=1, `run_multihost.sh` first moves grace-0 to the Envy (cordon `thinkpad`, delete grace-0, wait until it is Ready on `envy`, uncordon). `trace_conditions.sh` keeps the coordinator off grace-0's node, so the coordinator then runs on the laptop behind the delay, and the drain empties the Envy. `STEER=0` skips the move. In the delay runs without a drain, the placement is the scheduler's, and `context.txt` records it.

### Observer and clocks

The recorder and the polling in `trace_conditions.sh` must see the API server without the delay. On kind they ran kubectl inside the control-plane container. Here `tunnel.sh` opens an ssh tunnel from 127.0.0.1:16443 on the laptop to 127.0.0.1:6443 on the Envy. Its replies leave the Envy from port 22, which the filter does not match. The observer still crosses the Wi-Fi link, a few milliseconds each way.

On kind every timestamp came from the Envy's clock. Here the recorder and the trace scripts run on the laptop, the API server stamps objects with the Envy's clock, and each pod logs with the clock of its machine. Both machines use NTP. Before each trace, `context.txt` gets the offset between the two clocks, taken from the fastest of seven ssh round trips, with its error bound.

### Differences from the kind traces

- The nodes talk over 2.4 GHz Wi-Fi through the hotspot: RTT p50 14.8 ms, p99 27.7 ms and maximum 76 ms in the RQ16 measurement (200 samples). On 7 December the pings before the traces averaged 8 to 68 ms (`data/k3s_twohost/context.txt`). kind's nodes shared a Linux bridge.
- k3s runs the upstream 1.30.14 API server, scheduler and controller manager in one process with embedded etcd; kind runs them as kubeadm static pods (1.30.0).
- flannel VXLAN carries the pod traffic instead of kindnet.
- The machines differ: 16 threads on the Envy, 8 on the laptop.
- The control-plane delay reaches one of the two pod nodes (above).
- The observer crosses the link, and the timestamps come from two clocks (above).
- The coordinator's liveness probe has a timeout of 10 s instead of the kubelet's default of 1 s. The probe runs `bin/grace_convergence pid`, which boots a second BEAM to ask the running one for its pid. On the laptop that sometimes took longer than 1 s, and in the first run (session `k3s_20261207_2217`) the probe timed out 21 times and the kubelet restarted the coordinator five times: three times during `trace_v2_beyond`, once in fault F2 and once at the end of `trace_drain`. Each restart cleared the coordinator's rate history, so the next pod got g_max; apart from the run beyond the cap, no worker was lost. On kind the kubelet never restarted the coordinator. `apply_app.sh` and `run_multihost.sh` patch the timeout (`PROBE_TIMEOUT_S` in `lib.sh`), and the run reported in the paper (`data/k3s_twohost/`, session `k3s_20261207_2240`) used it. The first run, in `data/superseded/k3s_twohost_run1/`, was stopped during its second conditions run; its `events_at_stop.txt` holds the cluster's events at that moment.

The manifests apart from that timeout, the image, kind's kubelet settings for eviction and image garbage collection, the two CoreDNS replicas and kubectl 1.30 for the scripts stay as on kind.

## Image transfer

grace:v2 lives in the Envy's Docker (Docker 29.10.1 with the containerd image store). k3s has its own containerd, so the image has to be imported on both nodes. No registry is needed, because both manifests use `imagePullPolicy: IfNotPresent`.

`export_image.sh` (step 3) runs `docker save --platform linux/amd64 grace:v2 | zstd -T0 -3` into `~/grace-mh/grace-v2.tar.zst` and writes the image id and a layer fingerprint to `~/grace-mh/grace-v2.txt`. The fingerprint is a sha256 over the uncompressed layer digests, which Docker and k3s report alike whatever the tarball format. The setup scripts put the tarball into `/var/lib/rancher/k3s/agent/images/` before k3s starts, and k3s imports everything in that directory at each start. They then print the fingerprint k3s sees, which must equal `layers_sha256` in `grace-v2.txt`. `load_image.sh` imports by hand with `k3s ctr` and replaces the copy in the images directory; use it on both nodes after a rebuild of grace:v2.

Docker reports the image as 256,321,193 bytes uncompressed; the zstd tarball of the traced image was 84,337,685 bytes. Each node keeps the tarball and the unpacked layers.

## Downloads

`download.sh` fetches the first three (and the fourth with `AIRGAP=1`) on the laptop and checks them. The traces in `data/k3s_twohost/` used the three files, without the airgap archive.

| file or image | source | size | needed on |
|---|---|---|---|
| k3s binary v1.30.14+k3s2 | https://github.com/k3s-io/k3s/releases/download/v1.30.14%2Bk3s2/k3s | 70,574,232 bytes (67.3 MiB) | both; downloaded once, copied to the Envy |
| checksum list | https://github.com/k3s-io/k3s/releases/download/v1.30.14%2Bk3s2/sha256sum-amd64.txt | 359 bytes | both |
| install.sh at the release tag | https://raw.githubusercontent.com/k3s-io/k3s/v1.30.14%2Bk3s2/install.sh | 35,365 bytes, git blob e618672be144aaf70da60b33a7590f6700cc75a5 | both |
| airgap image archive (optional) | https://github.com/k3s-io/k3s/releases/download/v1.30.14%2Bk3s2/k3s-airgap-images-amd64.tar.zst | 157,992,842 bytes (150.7 MiB) | both; replaces the two pulls below |
| CoreDNS image, pulled by k3s | docker.io/rancher/mirrored-coredns-coredns:1.12.1 | 22,377,210 bytes compressed | each node that runs a CoreDNS replica, normally both |
| pause image, pulled by k3s | docker.io/rancher/mirrored-pause:3.6 | 296,517 bytes compressed | both |

Without the airgap archive, about 116 MB come from the internet: 70.6 MB for the three files, and up to 45.3 MB of image pulls that the machines make themselves during steps 6 and 9. With it, 228.6 MB come from the internet once and k3s pulls nothing; it also holds the images of the add-ons that are switched off, and k3s imports all of it at every start.

Copies over the hotspot between the machines, without internet: the k3s files from the laptop to the Envy (70.6 MB, or 228.6 MB with the archive), the image tarball from the Envy to the laptop, and the Envy's kubectl v1.30.0 (51,454,104 bytes) to the laptop.

Option (b) would instead pull docker.io/rancher/k3s:v1.30.14-k3s2 (75,844,191 bytes compressed) on each machine. Option (c) was not itemized.

## Runbook

Run the steps when no other measurement runs on the Envy. Only the download in step 2 can run earlier, because it involves the laptop alone. The times assume one pass without problems. From step 1 to the start of the first trace, expect 30 to 45 minutes.

### Step 1. Copy this directory to the Envy (laptop, no sudo, under a minute)

```
# laptop, no sudo
rsync -a --mkpath --exclude traces/ ./ alfa@192.168.43.209:projects/elixir-kubernetes-communication/01_cross_layer_grace_controller/code/k8s/multihost/
```

Repeat it after any change to the scripts or to `mh.env`.

### Step 2. Download k3s and create the cluster token (laptop, no sudo, 2 to 10 minutes)

```
# laptop, no sudo
bash download.sh                    # with the airgap archive: AIRGAP=1 bash download.sh
install -d -m 700 ~/.config/grace-mh
(umask 077; openssl rand -hex 32 > ~/.config/grace-mh/token)
```

The download time depends on the hotspot's mobile link. `download.sh` checks the binary against the checksum list and `install.sh` against its git blob id. Once the Envy is free, copy the files and the token there:

```
# laptop, no sudo
ssh alfa@192.168.43.209 'install -d -m 700 ~/.config/grace-mh && install -d ~/grace-mh/dl'
scp -p ~/grace-mh/dl/* alfa@192.168.43.209:grace-mh/dl/
scp -p ~/.config/grace-mh/token alfa@192.168.43.209:.config/grace-mh/token
```

### Step 3. Stop kind and export the image (Envy, no sudo, 2 to 3 minutes)

```
# on the Envy (ssh alfa@192.168.43.209), no sudo
docker ps --format '{{.Names}}'     # grace2-control-plane, grace2-worker, grace2-worker2
docker stop grace2-control-plane grace2-worker grace2-worker2
pgrep -c beam.smp                   # expect 0
cd ~/projects/elixir-kubernetes-communication/01_cross_layer_grace_controller/code/k8s/multihost
bash export_image.sh
```

Nothing in k3s collides with kind. kind publishes its API server on 127.0.0.1:38595, its kubelets listen inside their containers, and its network 172.18.0.0/16 does not overlap the pod and service ranges 10.42.0.0/16 and 10.43.0.0/16. kind is stopped to keep the Envy quiet and to free memory. Stopping it also rules out one mistake: an unpatched `trace_conditions.sh` would `docker exec` into a running kind control plane and record the wrong cluster. `docker stop` keeps the cluster for later. `kind delete cluster --name grace2` works too, but then `code/k8s/setup_v2.sh` has to rebuild it.

Export the grace:v2 that the latest kind traces ran with, since a rebuild changes the fingerprint.

### Step 4. Copy the image and kubectl 1.30 to the laptop (laptop, no sudo, 1 to 3 minutes)

```
# laptop, no sudo
scp -p alfa@192.168.43.209:grace-mh/grace-v2.tar.zst alfa@192.168.43.209:grace-mh/grace-v2.txt ~/grace-mh/
install -d ~/grace-mh/bin
scp -p alfa@192.168.43.209:.local/bin/kubectl ~/grace-mh/bin/kubectl
~/grace-mh/bin/kubectl version --client     # Client Version: v1.30.0
```

This kubectl is the one the kind traces used. The laptop's own `/usr/local/bin/kubectl` is v1.35.0, five minor versions above the cluster and outside kubectl's supported skew of one. `bin/kubectl` in this directory runs the copy, or, if it is missing, the kubectl built into k3s (1.30.14) once step 7 has installed k3s on the laptop.

### Step 5. Preflight (laptop, no sudo, about a minute)

```
# laptop, no sudo
bash preflight.sh
```

On each machine it checks the address, that k3s is absent, the free ports (TCP 6444, 10248 to 10250 and 10256 on both; on the Envy also TCP 6443, 2379 to 2381, 10257, 10259 and UDP 8472), disk, memory, the files from steps 2 to 4, the binary's checksum and NTP. Between the machines it checks ssh and 1500-byte frames with DF set, and records ping and the clock offset. On the Envy it also looks for running containers and BEAM processes. It ends with "preflight passed" or with FAIL lines. Its first run saves the kernel settings that `teardown.sh` restores, in `~/grace-mh/before.txt` on each machine.

### Step 6. k3s server on the Envy (user runs with sudo, 2 to 4 minutes)

```
# laptop: opens a terminal on the Envy; user runs with sudo (sudo asks for the Envy's password)
ssh -t alfa@192.168.43.209 'cd ~/projects/elixir-kubernetes-communication/01_cross_layer_grace_controller/code/k8s/multihost && sudo bash setup_server.sh'
```

`setup_server.sh` adds the ufw rules (see Firewall), installs `/usr/local/bin/k3s` after a checksum check, and writes `/etc/rancher/k3s/config.yaml`: node name `envy`, node IP and advertised address 192.168.43.209, flannel VXLAN on wlo1, embedded etcd without scheduled snapshots, the add-ons kind does not run switched off (Traefik, ServiceLB, metrics-server, local-path storage, the network policy controller, the Helm controller), and kind's kubelet settings (eviction thresholds at 0%, image garbage collection only at 100% disk use). It then puts the image tarballs where k3s imports them and runs `install.sh` with downloads, boot-time enabling and the kubectl, crictl and ctr links switched off. Finally it starts the `k3s` service, waits until node `envy` is Ready, and writes `~/.kube/grace-mh.yaml` for you (server https://192.168.43.209:6443, context `grace-mh`, mode 0600).

The last lines list the images in k3s's containerd and print `grace:v2 layers_sha256=...`, which must equal `layers_sha256` in `~/grace-mh/grace-v2.txt`. If they say that grace:v2 is not loaded, run `sudo bash load_image.sh` on the Envy (user runs with sudo).

The services are not enabled at boot. After a reboot, start them again (`sudo systemctl start k3s` on the Envy, `sudo systemctl start k3s-agent` on the laptop) or tear down.

### Step 7. k3s agent on the laptop (user runs with sudo, 2 to 3 minutes)

```
# laptop, user runs with sudo
sudo bash setup_agent.sh
```

It first checks that 192.168.43.209:6443 answers, then does for an agent what step 6 does: binary, `/etc/rancher/k3s/config.yaml` (server URL, token, node name `thinkpad`, node IP 192.168.43.241, flannel on wlp0s20f3, the same kubelet settings), the pre-loaded image, `install.sh` for the `k3s-agent` service (not enabled at boot), start, and a wait until flannel has the node's pod subnet. Compare the printed fingerprint with `grace-v2.txt` again. The laptop's ufw is disabled, so this step adds no firewall rules.

### Step 8. Kubeconfig on the laptop (laptop, no sudo, under a minute)

```
# laptop, no sudo
mkdir -p ~/.kube
scp -p alfa@192.168.43.209:.kube/grace-mh.yaml ~/.kube/grace-mh.yaml
chmod 600 ~/.kube/grace-mh.yaml
KUBECONFIG=~/.kube/grace-mh.yaml bin/kubectl get nodes -o wide    # envy and thinkpad, both Ready
```

The file holds a cluster-admin client certificate. `~/.kube/config` and its kind contexts stay as they are; the scripts here select the new file through `KUBECONFIG`.

### Step 9. Deploy the application and check the cluster (laptop, no sudo, 3 to 6 minutes)

```
# laptop, no sudo
bash apply_app.sh
```

It applies the three manifests, adds the coordinator's preference for the laptop, scales CoreDNS to two replicas and waits for every pod. Then it checks that both nodes are Ready, that the three BEAM nodes are connected (Erlang distribution across the machines, which needs VXLAN), and that the coordinator reaches /healthz on each application pod over the pod network. It ends with "cluster checks passed" and writes `traces/cluster_<date>.txt` with versions, nodes, placement, image ids, clock offset and ping. If the nodes are Ready but the checks across the machines fail, see the first item under Risks.

### Step 10. Control-plane delay helper (Envy, user runs with sudo, 2 minutes)

Only the runs trace_cond_delay100, trace_cond_delay300 and trace_cond_combined need it.

```
# laptop: opens a terminal on the Envy; user runs with sudo
ssh -t alfa@192.168.43.209 'cd ~/projects/elixir-kubernetes-communication/01_cross_layer_grace_controller/code/k8s/multihost && sudo bash install_netem_helper.sh'
```

This installs `/usr/local/sbin/grace-netem`, owned by root, which accepts only `on MS` (MS from 1 to 2000), `off` and `show`. It also installs `/etc/sudoers.d/grace-netem`, a rule that lets alfa run that one program without a password; the unattended runner needs it to switch the delay over ssh. With `--no-sudoers` you get the program alone. Then start step 12 with `NETEM_MODE=manual`: the runner prints each `sudo /usr/local/sbin/grace-netem ...` command and waits until it sees the qdisc change, so someone has to be at the Envy.

Test it from the laptop:

```
# laptop, no sudo
source shell_env.sh
time kubectl get --raw /readyz
bash netem_remote.sh on 100
bash netem_remote.sh show
time kubectl get --raw /readyz      # about 300 ms slower: the TCP handshake, the TLS handshake and the reply each wait once
ping -c 5 192.168.43.209            # unchanged, ICMP is not delayed
bash netem_remote.sh off
```

### Step 11. Wi-Fi power saving on the laptop (optional; user runs with sudo; seconds)

```
# laptop, user runs with sudo
sudo iw dev wlp0s20f3 set power_save off
```

Power saving is on on both machines. Turning it off on the laptop can reduce latency spikes on frames to the laptop. The Envy has no `iw`, so its setting stays. `preflight.sh` saved the laptop's setting and `teardown.sh` puts it back. Keep one setting for a whole session.

### Step 12. Traces (laptop, no sudo, about 40 minutes)

```
# laptop, no sudo
setsid nohup systemd-inhibit --what=sleep:idle --why=grace-traces bash run_multihost.sh > ~/grace-mh/run.log 2>&1 < /dev/null &
tail -f ~/grace-mh/run.log
```

`run_multihost.sh` runs the groups v2, faults, drain, overhead and conditions, with the settings and in the order of `code/k8s/run_traces_v2.sh` and `code/k8s/run_conditions.sh`. `bash run_multihost.sh conditions` runs one group. `SESSION=name` names the output directory (default: date and time); `STEER=0` and `NETEM_MODE=manual` are described above. Before the first trace it runs `apply_app.sh --check` and stops if a check fails. The first trace starts about a minute after launch.

The output goes to `traces/SESSION/` under the names used in `data/`: `trace_v2_cold`, `trace_v2_warm`, `trace_v2_beyond`, `trace_faults_v2`, `trace_drain`, `k8s_coord_overhead.txt`, `trace_cond_delay0`, `trace_cond_delay100`, `trace_cond_delay300`, `trace_cond_drain`, `trace_cond_combined`, `results_k8s_conditions.csv`, `results_k8s_conditions_runs.csv` and `trace_cond_summary.txt`. Next to them are `session.txt` (settings, repository revision), `cluster_check.txt`, and `context.txt` (placement, clock offset, ping, load and Wi-Fi signal before each trace). The paper's session ran from an earlier location of this directory, so the paths printed in its `run_console.out` and in some trace files read `revision/multihost_k8s/traces/k3s_20261207_2240/` instead of `code/k8s/multihost/traces/`; the files themselves are in `data/k3s_twohost/`.

On kind the first four groups took about 25 minutes. The session in `data/k3s_twohost/` took 40 minutes: 19 for the first four groups and 20 for the conditions. Keep the laptop on mains power with the lid open, because `systemd-inhibit` blocks sleep on idle but not on closing the lid.

### Step 13. Teardown

See Teardown below.

## Firewall

The Envy runs ufw, with incoming and routed traffic denied by default. `firewall_envy.sh open`, which `setup_server.sh` calls, adds these rules, each with the comment grace-mh (listed for reference):

```
# Envy, user runs with sudo
sudo ufw allow from 192.168.43.241 to any port 6443 proto tcp comment grace-mh    # agent and the laptop's kubectl: k3s supervisor and API server
sudo ufw allow from 192.168.43.241 to any port 8472 proto udp comment grace-mh    # flannel VXLAN
sudo ufw allow from 192.168.43.241 to any port 10250 proto tcp comment grace-mh   # kubelet
sudo ufw allow from 10.42.0.0/16 to any comment grace-mh                          # pods on the Envy calling the API server
sudo ufw allow from 10.43.0.0/16 to any comment grace-mh                          # service addresses
```

A pod on the Envy that calls the API server at its service address (10.43.0.1:443) reaches 192.168.43.209:6443 after kube-proxy's rewrite, with its pod address as source, so the pod range needs an incoming rule. The rules for the service range and for port 10250 follow the k3s documentation; nothing on the laptop calls the Envy's kubelet in this setup, since metrics-server is off. No `ufw route` rules are needed, because forwarded pod traffic passes the FORWARD chain through the accept rules that flannel adds for 10.42.0.0/16. The older rules for the Erlang experiments (4369 and 9100:9105 from the laptop) are not needed by k3s and stay.

Removal, as `firewall_envy.sh close` does it (`teardown.sh` calls it):

```
# Envy, user runs with sudo
sudo ufw status numbered | grep grace-mh
sudo ufw --force delete N           # N from that list; start with the highest number, repeat for each rule
```

The scripts open nothing on the laptop. If the laptop runs a firewall, allow UDP 8472 and TCP 10250 from the Envy, and traffic from 10.42.0.0/16 and 10.43.0.0/16, while the cluster runs, and remove those rules afterwards.

## Changes to the trace scripts

No file elsewhere under `code/` has to change. The scripts here supply the cluster through the environment and call the trace scripts with their own output paths.

1. `trace_conditions.sh` reaches into kind twice through `docker exec grace2-control-plane`: for the observer (`KQ`, which also goes to `k8s_recorder.py` as `RECORDER_KUBECTL`) and for the delay (`tc ... dev eth0`). `patches/trace_conditions.sh.patch` replaces both with optional settings, `OBSERVER_KUBECTL` and `NETEM_ON`, `NETEM_OFF`, `NETEM_SHOW`. Unset, the script behaves as before on kind; the only visible change is that `conditions.txt` logs the whole observer command instead of its first word, which `trace_conditions_summary.py` still parses. Apply it from the project root with `patch -p1 < code/k8s/multihost/patches/trace_conditions.sh.patch` (no sudo) and undo it with `patch -p1 -R` and the same file. Without it, `run_multihost.sh` writes a patched copy to `traces/SESSION/.work/code/k8s/`, next to links to the helper scripts it calls, and runs that.
2. All trace scripts call plain `kubectl` with the current kubeconfig. `run_multihost.sh` and `shell_env.sh` set `KUBECONFIG=~/.kube/grace-mh.yaml`.
3. The trace scripts also put `~/.local/bin` first in PATH. On the Envy that directory holds kubectl 1.30.0; on the laptop it holds no kubectl, so `bin/kubectl` (1.30), which the scripts here put first, is the one used. `preflight.sh` warns if a kubectl appears in the laptop's `~/.local/bin`.
4. No trace script names a node: `trace_drain.sh` and `trace_conditions.sh` look up the node of a pod. The kind node names occur only in `trace_conditions.sh` (item 1) and in `setup_v2.sh`, which builds the kind cluster and is replaced here by steps 3 to 9.
5. `run_traces_v2.sh` and `run_conditions.sh` write fixed paths under `data/`, and every trace script starts with `rm -rf "$OUT"`, so they must not run against this cluster. `run_multihost.sh` replaces them.
6. `trace_drain.sh` needs no change. It drains the node of grace-2 and then the node of grace-1. When one of them is the Envy, the drain evicts its pods while the k3s server process keeps running.
7. `coord_overhead.sh` does not use metrics-server, which is off.
8. Not covered: the RQ7 scripts `netem.sh`, `netem_jitter.sh`, `faults.sh` and `legacy/`, which expect a kind cluster named grace.

To run a single trace by hand on the laptop:

```
# laptop, no sudo, from the project root
source code/k8s/multihost/shell_env.sh
OUT=$MH/traces/manual/trace_v2_cold BACKLOGS="50 150 300" RESTART_COORD=1 bash code/k8s/trace_v2.sh
```

For `trace_conditions.sh` by hand, start `tunnel.sh` first and use the patched script.

## Teardown

Run it on the laptop first, then on the Envy; 5 to 10 minutes in all. If a run is still going, stop it, then switch off the delay and close the tunnel:

```
# laptop, no sudo
pkill -s "$(pgrep -o -f 'why=grace-traces')"
bash netem_remote.sh off; bash tunnel.sh stop
```

Then remove the cluster:

```
# laptop, user runs with sudo
sudo bash teardown.sh
```

```
# laptop: opens a terminal on the Envy; user runs with sudo
ssh -t alfa@192.168.43.209 'cd ~/projects/elixir-kubernetes-communication/01_cross_layer_grace_controller/code/k8s/multihost && sudo bash teardown.sh'
```

`teardown.sh` finds out whether it runs on the server or the agent, and then:

1. runs k3s's uninstall script (`k3s-agent-uninstall.sh` or `k3s-uninstall.sh`). It stops k3s and every pod; unmounts and deletes `/var/lib/rancher/k3s`, `/var/lib/kubelet`, `/etc/rancher/k3s`, `/run/k3s`, `/run/flannel` and `/var/lib/cni`; deletes cni0, flannel.1 and the veths; drops every iptables rule that mentions KUBE-, CNI- or flannel, leaving Docker's, ufw's, tailscale's and libvirt's rules; and removes the binary, the service unit and itself. It also runs `tailscale set --advertise-routes=`, which changes nothing here: the Envy advertises no routes, and tailscaled is stopped on the laptop.
2. removes what that script leaves: `/etc/rancher/node`, `/var/log/pods`, `/var/log/containers`, the then empty `/etc/rancher` and `/var/lib/rancher`, the two kubeconfigs and the token in your home directory.
3. on the Envy, deletes the grace-mh ufw rules, the netem helper and its sudoers rule.
4. removes a qdisc left on the Wi-Fi interface.
5. writes back the kernel settings saved by `preflight.sh` (the kubelet sets vm.overcommit_memory, kernel.panic and kernel.panic_on_oops, kube-proxy sets route_localnet and the conntrack sizes, k3s turns on forwarding) and the laptop's Wi-Fi power saving.
6. looks for leftovers (interfaces, iptables rules, mounts, processes, listening ports, the binary), on the Envy also for Docker's iptables chains and the ufw rules, and ends with "clean" or with what is left.

Then bring kind back on the Envy:

```
# Envy, no sudo
docker start grace2-control-plane grace2-worker grace2-worker2
kubectl --context kind-grace2 get nodes        # three nodes Ready after a minute or two
```

If kind does not come back, `kind delete cluster --name grace2` and `bash code/k8s/setup_v2.sh` rebuild it. If `teardown.sh` reported Docker's chains missing, `sudo systemctl restart docker` (user runs with sudo) recreates them, restarting the running containers.

When everything is done, on each machine and without sudo, copy `~/grace-mh/run.log` into the session's trace directory as `run_console.out` and delete `~/grace-mh` (downloads, image tarball, kubectl copy, saved settings). Until a reboot, the kernel modules that k3s loaded (overlay, br_netfilter, vxlan and netfilter modules) stay loaded, and the system journal keeps the k3s entries. The traces stay in `traces/`; the paper's session was copied from there to `data/k3s_twohost/`.

## Risks

- UDP 8472 passed between the hotspot's clients in our sessions; another network may drop it. If it is dropped, both nodes still become Ready (they use TCP 6443), but pods on different machines cannot reach each other, and `apply_app.sh` fails its BEAM and /healthz checks. `ip -s link show flannel.1` on the Envy (no sudo) tells the cases apart while `bash apply_app.sh --check` runs. If its RX counter grows, VXLAN arrives and ufw's forward chain is the suspect: add `sudo ufw route allow from 10.42.0.0/16 comment grace-mh` and `sudo ufw route allow to 10.42.0.0/16 comment grace-mh` (user runs with sudo; teardown removes them with the other grace-mh rules). If it stays flat, the hotspot drops the packets, and the fallback is flannel's host-gw backend, plain routes that need both machines on one layer-2 network, which hotspot clients share. For that, tear down, change `flannel-backend: "vxlan"` to `"host-gw"` in `setup_server.sh` (flannel options are set on the server only) and set up again. host-gw has no encapsulation, so record the backend with the traces.
- MTU: 1500-byte frames with DF pass, so VXLAN fits; flannel sets 1450 on flannel.1 and in the pods. `preflight.sh` checks again.
- Image import: Docker 29 with the containerd image store writes an OCI layout with an image index, and k3s 1.30 bundles containerd 1.7. `--platform linux/amd64` leaves out the build attestation, the usual cause of import errors. If the import still fails, the setup scripts report grace:v2 as not loaded, and `journalctl -u k3s` or `journalctl -u k3s-agent` gives the reason. Then try `load_image.sh`; if that fails as well, export without `--platform` and import again.
- The image pulls at first start (pause, CoreDNS) need internet on both machines unless the airgap archive is used. Docker Hub limits anonymous pulls; four pulls are far below the limit.
- Clocks: during the session in `data/k3s_twohost/` the Envy's clock ran 3 to 39 ms ahead of the laptop's, with error bounds of 7 to 17 ms. Events from the two machines in one trace carry that uncertainty, and `context.txt` records it before each trace.
- Observer: if the tunnel is down when a conditions run starts, `trace_conditions.sh` falls back to plain kubectl, whose replies are delayed. `conditions.txt` then shows `observer=kubectl` instead of `observer=kubectl,--kubeconfig,...`; check it after each run.
- Addresses: the hotspot leases them by DHCP. If one changes, the cluster breaks, because the node addresses, the server URL and the certificate are fixed at setup. Tear down, update `mh.env` and set up again.
- Wi-Fi: latency spikes (76 ms maximum in RQ16), power saving, other devices on the hotspot. `context.txt` records ping and signal before each trace.
- netem on Wi-Fi: both interfaces run without a qdisc by default (noqueue, with mac80211 queueing internally). The prio qdisc exists only while a delay is on, and other traffic on wlo1 then passes its FIFO bands. Step 10 tests it.
- Laptop resources: 8 threads, about 4 GiB of free memory when checked, and a disk 94% full. k3s, the images and the logs need about 1 GB (an estimate), and `preflight.sh` requires 5 GB free. The kind kubelet settings in the setup scripts keep the full disk from evicting pods or deleting the image.
- `preflight.sh` warns if containers or BEAM processes run on the Envy.
- The sudoers rule of step 10 gives passwordless root for one program with three fixed commands; `teardown.sh` removes it.
- `docker start` usually brings a stopped kind cluster back; if not, it has to be rebuilt (Teardown).
- `teardown.sh` restores the kernel settings that `preflight.sh` saw. On the Envy those already include the values that kind's kubelets set.

## Files

| file | runs on | sudo | purpose |
|---|---|---|---|
| `README.md` | | | this runbook |
| `mh.env` | both | | addresses, interfaces, node names, version, paths |
| `lib.sh` | both | | shared functions, sourced by the scripts |
| `download.sh` | laptop | no | downloads and checks the k3s files |
| `export_image.sh` | Envy | no | grace:v2 to a zstd tarball, with id and fingerprint |
| `preflight.sh` | laptop, and the Envy over ssh | no | read-only checks; saves the kernel settings |
| `firewall_envy.sh` | Envy | yes | ufw rules: open, close, status |
| `setup_server.sh` | Envy | yes | k3s server |
| `setup_agent.sh` | laptop | yes | k3s agent |
| `load_image.sh` | either | yes | imports a grace:v2 tarball into k3s |
| `apply_app.sh` | laptop | no | deploys the manifests, checks the cluster |
| `bin/kubectl` | laptop | no | kubectl 1.30 for the scripts |
| `shell_env.sh` | laptop | no | environment for manual runs, sourced |
| `tunnel.sh` | laptop | no | ssh tunnel for the undelayed observer |
| `grace-netem.sh` | Envy | yes | template of `/usr/local/sbin/grace-netem` |
| `install_netem_helper.sh` | Envy | yes | installs or removes the helper and its sudoers rule |
| `netem_remote.sh` | laptop | no | switches the delay over ssh |
| `run_multihost.sh` | laptop | no | runs the traces into `traces/SESSION/` |
| `teardown.sh` | both | yes | removes the cluster and restores the machines |
| `patches/trace_conditions.sh.patch` | | | change to `code/k8s/trace_conditions.sh`, applied to a copy at run time |
