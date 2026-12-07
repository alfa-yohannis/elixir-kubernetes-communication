import Config

# In Kubernetes the termination hook drains until the backlog is empty. The deadline that matters is
# the grace the coordinator gave this pod's DELETE/eviction (metadata.deletionGracePeriodSeconds),
# which the kubelet enforces; :hook_cap only bounds a drain nothing else would stop.
config :grace_convergence, grace_policy: :until_done, hook_cap: 600

# In Kubernetes, form the cluster via libcluster's Kubernetes strategy, which lists the pods labelled
# app=grace through the API server. (Requires RBAC for the pod to list pods; see ../k8s/rbac.yaml.)
config :grace_convergence, :topologies,
  k8s: [
    strategy: Cluster.Strategy.Kubernetes,
    config: [
      mode: :ip,
      kubernetes_ip_lookup_mode: :pods,
      kubernetes_node_basename: "grace",
      kubernetes_selector: "app=grace",
      kubernetes_namespace: "default",
      polling_interval: 3_000
    ]
  ]
