defmodule CodexPoolerWeb.Admin.RequestLogsFiltersLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Pools
  alias CodexPoolerWeb.Admin.UpstreamCockpitReadModel

  @detection_timeout_ms 15_000

  setup :register_and_log_in_user

  setup %{scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "request-log-filters", name: "Request Log Filters"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{pool: pool, api_key: api_key}
  end

  test "a model chosen from the menu does not list models whose names contain it", %{conn: conn} = context do
    short = request_fixture(context, %{requested_model: "sample-5"})
    long = request_fixture(context, %{requested_model: "sample-5-codex"})

    view = open!(conn, ~p"/admin/request-logs")
    view |> element("#request-log-model-filter [data-role='model-filter-option'][data-model='sample-5']") |> render_click()
    assert_patch(view, ~p"/admin/request-logs?model=sample-5")
    settle!(view)

    assert has_element?(view, "#request-log-row-#{short.id}")
    refute has_element?(view, "#request-log-row-#{long.id}")
  end

  # Every change of the field replaces the page: a history entry, the filter
  # options and a search of a partial id over the whole request history.
  test "a typed request id waits for a pause instead of searching at every key", %{conn: conn} do
    view = open!(conn, ~p"/admin/request-logs")
    assert has_element?(view, "#filters_request_id[phx-debounce]")
  end

  # The debug sections of a request are shown in its drawer only. Built for all
  # rows, they were about half the work of every live refresh.
  test "the rows are read without the debug sections and the opened request with them", %{conn: conn} = context do
    %{assignment: assignment} = upstream_assignment_fixture(context.pool)
    request = request_fixture(context)
    attempt_fixture(request, assignment)

    view = open!(conn, ~p"/admin/request-logs")
    assert [row] = :sys.get_state(view.pid).socket.assigns.request_logs.items
    assert row.id == request.id
    refute Map.has_key?(row, :debug)

    view |> element("#request-log-row-#{request.id}") |> render_click()
    assert_patch(view)
    assert has_element?(view, "#request-log-detail-attempt-1")
  end

  test "rows of the previous filter do not pass for the answer to the new one", %{conn: conn} = context do
    request = request_fixture(context, %{status: "succeeded"})
    view = open!(conn, ~p"/admin/request-logs")
    refute has_element?(view, "#admin-request-logs[data-outdated]")

    release = hold_request_queries!(view)
    view |> element("#request-log-status-filter [data-status='failed']") |> render_click()
    assert has_element?(view, "#admin-request-logs[data-outdated] #request-log-row-#{request.id}")
    release.()
    settle!(view)
    refute has_element?(view, "#admin-request-logs[data-outdated]")
    refute has_element?(view, "#request-log-row-#{request.id}")

    # A live refresh keeps the same question, so its rows stay a valid answer.
    view = open!(conn, ~p"/admin/request-logs")
    release = hold_request_queries!(view)
    send(view.pid, :refresh_request_logs_from_events)
    assert has_element?(view, "#admin-request-logs-live[aria-busy='true']")
    refute has_element?(view, "#admin-request-logs[data-outdated]")
    release.()
    settle!(view)
  end

  test "the recent event of an account opens a request that another account finished", %{conn: conn, scope: scope, pool: pool} = context do
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    %{assignment: other_assignment} = upstream_assignment_fixture(pool)
    request = request_fixture(context, %{status: "succeeded"})
    attempt_fixture(request, assignment, %{attempt_number: 1, status: "failed"})
    attempt_fixture(request, other_assignment, %{attempt_number: 2, status: "succeeded"})

    assert {:ok, cockpit} = UpstreamCockpitReadModel.load_visible(scope, identity.id)
    assert [%{link: link}] = Enum.filter(cockpit.recent_events.items, &(&1.request_id == request.id))

    assert conn |> open!(link) |> has_element?("#request-log-row-#{request.id}")
  end

  # Keeps the page's own queries over `requests` waiting until the returned
  # function runs, so the state between a change and its result can be read.
  defp hold_request_queries!(view) do
    handler_id = {__MODULE__, make_ref()}
    test_pid = self()
    view_pid = view.pid
    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if metadata[:source] == "requests" and view_pid in Process.get(:"$callers", []) do
            owner_ref = Process.monitor(test_pid)
            send(test_pid, {handler_id, self()})

            receive do
              {^handler_id, :release} -> Process.demonitor(owner_ref, [:flush])
              {:DOWN, ^owner_ref, :process, ^test_pid, _reason} -> exit(:shutdown)
            end
          end
        end,
        nil
      )

    fn ->
      assert_receive {^handler_id, query_pid}, @detection_timeout_ms
      :telemetry.detach(handler_id)
      send(query_pid, {handler_id, :release})
    end
  end

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    settle!(view)
    view
  end

  defp settle!(view, deadline \\ System.monotonic_time(:millisecond) + @detection_timeout_ms) do
    _ = render_async(view, @detection_timeout_ms)
    assigns = :sys.get_state(view.pid).socket.assigns

    if assigns.request_logs_loading? or assigns.request_logs_running? do
      if System.monotonic_time(:millisecond) >= deadline, do: flunk("request logs did not finish loading")

      receive do
      after
        1 -> settle!(view, deadline)
      end
    end
  end
end
