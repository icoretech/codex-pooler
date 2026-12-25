defmodule CodexPoolerWeb.Admin.RequestLogsFiltersLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Pools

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
