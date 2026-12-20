defmodule Magpie.Retry do
  @moduledoc false

  # Retries for the upload steps Req cannot repeat by itself. Dropbox's API is
  # POST-only, so the HTTP layer never repeats a write; these steps are safe to
  # repeat for reasons only the upload flow knows:
  #
  #   * `:idempotent` — repeating the step cannot duplicate anything, because
  #     the caller reconciles a repeated request against the session offset.
  #     Every transient failure is retried, including lost responses.
  #   * `:rejected` — the step commits a file. It is repeated only when Dropbox
  #     said it did not run (rate limit, `too_many_write_operations`), never
  #     after a lost response.
  #
  # The client's `:retry` setting applies: `false` disables these retries,
  # `:max_retries` and `:delay` bound them, and the execution budget is never
  # exceeded by a wait.

  alias Magpie.Error

  @transient_statuses [408, 429, 500, 502, 503, 504]

  @doc """
  Runs `fun`, which receives the number of retries made so far and returns
  `{:ok, term}` or `{:error, term}`. Transport exceptions raised by the last
  attempt are raised again.
  """
  def run(client, endpoint, policy, fun) when policy in [:idempotent, :rejected] do
    attempt(client, endpoint, policy, fun, 0)
  end

  @doc "Waits before repeating a step whose failure was reported inside a response."
  def pause(client, endpoint, %Error{} = error, count) do
    case delay(client, {:error, error}, count) do
      nil -> :halt
      delay -> wait(client, endpoint, {:error, error}, count, delay)
    end
  end

  defp attempt(client, endpoint, policy, fun, count) do
    outcome =
      try do
        fun.(count)
      rescue
        error in [Req.TransportError, Req.HTTPError] -> {:raised, error, __STACKTRACE__}
      end

    with true <- retryable?(policy, outcome),
         delay when is_integer(delay) <- delay(client, outcome, count),
         :ok <- wait(client, endpoint, outcome, count, delay) do
      attempt(client, endpoint, policy, fun, count + 1)
    else
      _ -> finish(outcome)
    end
  end

  defp finish({:raised, error, stacktrace}), do: reraise(error, stacktrace)
  defp finish(outcome), do: outcome

  # A rate limit and `too_many_write_operations` both mean the step did not run.
  defp retryable?(policy, {:error, %Error{} = error} = outcome) do
    error.status == 429 or Error.too_many_write_operations?(error) or
      (policy == :idempotent and transient?(outcome))
  end

  defp retryable?(:idempotent, outcome), do: transient?(outcome)
  defp retryable?(:rejected, _outcome), do: false

  defp transient?({:error, %Error{status: status}}), do: status in @transient_statuses

  defp transient?({:raised, %Req.TransportError{reason: reason}, _}),
    do: reason in [:timeout, :econnrefused, :closed]

  defp transient?({:raised, %Req.HTTPError{protocol: :http2, reason: reason}, _}),
    do: reason in [:unprocessed, :pool_not_available]

  defp transient?(_), do: false

  # `nil` when the client does not allow another retry.
  defp delay(client, outcome, count) do
    case Magpie.Client.option(client, :retry, []) do
      false ->
        nil

      config ->
        config = if is_list(config), do: config, else: []

        if count < Keyword.get(config, :max_retries, 3),
          do: configured_delay(Keyword.get(config, :delay), outcome, count)
    end
  end

  defp configured_delay(nil, outcome, count), do: retry_after(outcome) || backoff(count)

  defp configured_delay(fun, _outcome, count) when is_function(fun, 1), do: valid!(fun.(count))
  defp configured_delay(ms, _outcome, _count), do: valid!(ms)

  @doc "Exponential backoff in milliseconds, shortened by up to 10% of jitter."
  def backoff(count),
    do: trunc(Integer.pow(2, min(count, 20)) * 1000 * (1 - 0.1 * :rand.uniform()))

  defp valid!(delay) when is_integer(delay) and delay >= 0, do: delay
  defp valid!(_), do: raise(ArgumentError, "invalid retry delay")

  defp retry_after({:error, %Error{retry_after: ms}}) when is_integer(ms), do: ms
  defp retry_after(_), do: nil

  defp wait(client, endpoint, outcome, count, delay) do
    remaining = Magpie.Budget.remaining(Map.get(client, :deadline))

    if remaining == :infinity or delay < remaining do
      :telemetry.execute(
        [:magpie, :request, :retry],
        %{retry_count: count + 1, delay: delay},
        Map.merge(metadata(client, endpoint), failure(outcome))
      )

      if delay > 0, do: Process.sleep(delay)
      :ok
    else
      :halt
    end
  end

  defp metadata(client, endpoint) do
    %{
      method: :post,
      endpoint: endpoint,
      operation: endpoint |> String.trim_leading("/") |> String.replace("/", "."),
      account_id: Magpie.Client.option(client, :account_id)
    }
  end

  defp failure({:error, %Error{} = error}),
    do: %{status: error.status, request_id: error.request_id, retry_after: error.retry_after}

  defp failure({:raised, exception, _}), do: %{exception: exception}
end
