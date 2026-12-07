import Config

# Runtime switches for the Kubernetes release (read when the VM boots, so one image serves every
# experiment): GRACE_HANDOFF_MODE = basic | quiesced, GRACE_POLICY = until_done | m3 | ...
if config_env() == :prod do
  if mode = System.get_env("GRACE_HANDOFF_MODE") do
    config :grace_convergence, handoff_mode: String.to_atom(mode)
  end

  if policy = System.get_env("GRACE_POLICY") do
    config :grace_convergence, grace_policy: String.to_atom(policy)
  end
end
