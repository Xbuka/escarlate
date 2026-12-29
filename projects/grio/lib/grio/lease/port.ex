defmodule Grio.Lease.Port do
  @moduledoc """
  Hexagonal port for atomic GitHub Plane 2 lease persistence.
  """

  alias Grio.Lease.Contract

  @callback fetch_state(repo :: String.t(), issue_number :: pos_integer(), opts :: keyword()) ::
              {:ok, Contract.lease()} | {:error, term()}

  @callback apply_claim(lease :: Contract.lease(), opts :: keyword()) ::
              {:ok, Contract.lease()} | {:error, term()}

  @callback apply_heartbeat(lease :: Contract.lease(), opts :: keyword()) ::
              {:ok, Contract.lease()} | {:error, term()}

  @callback apply_release(lease :: Contract.lease(), opts :: keyword()) ::
              {:ok, Contract.lease()} | {:error, term()}

  @callback apply_expire(lease :: Contract.lease(), opts :: keyword()) ::
              {:ok, Contract.lease()} | {:error, term()}
end
