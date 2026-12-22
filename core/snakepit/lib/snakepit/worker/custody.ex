defmodule Snakepit.Worker.Custody do
  @moduledoc """
  Host-side deployment policy. Never infer guarantees from a provider name.
  Check advertised facts before acquisition and observed facts before admission.
  A failed post-launch check leaves custody and cleanup with the original owner.
  """
  alias Snakepit.Core.Error

  @type policy :: %{
          lifetime: :vm_bound | :independent,
          containment: :root | :tree,
          recovery: :none | :reclaim | :reattach
        }

  # Recovery actions are independent capabilities. Reclaiming an orphan does
  # not authorize resuming a lease or adopting prior foreign object handles.
  def check(
        %{lifetime: life, containment: scope, recovery: recovery} = policy,
        %{lifetime: life, containment: actual, recovery_actions: actions}
      )
      when map_size(policy) == 3 and life in [:vm_bound, :independent] and
             scope in [:root, :tree] and actual in [:root, :tree] and
             recovery in [:none, :reclaim, :reattach] and is_list(actions) do
    if (scope == actual or actual == :tree) and recovery in actions and
         (recovery != :reattach or life == :independent),
       do: :ok,
       else: {:error, Error.new(:custody_unsatisfied)}
  end

  def check(_, _), do: {:error, Error.new(:invalid_custody)}
end
