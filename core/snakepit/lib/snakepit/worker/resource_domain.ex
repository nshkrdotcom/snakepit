defmodule Snakepit.Worker.ResourceDomain do
  @moduledoc "Worker-specific projection into neutral resource-domain identity. Other backends need no worker."
  def identity(%{
        authority_id: authority,
        authority_epoch: epoch,
        worker_id: worker,
        incarnation_id: incarnation
      }) do
    %{
      authority_id: authority,
      authority_epoch: epoch,
      domain_id: worker,
      domain_epoch: incarnation
    }
  end
end
