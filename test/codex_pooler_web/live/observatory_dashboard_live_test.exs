defmodule CodexPoolerWeb.ObservatoryDashboardLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import CodexPooler.PoolerFixtures

  alias CodexPooler.Access.APIKey
  alias CodexPooler.Accounting.Usage.Observatory
  alias CodexPooler.Repo
  alias CodexPoolerWeb.ObservatoryControllerTestHelpers
  alias CodexPoolerWeb.ObservatoryLive

  @login_path "/observatory/login"
  @observatory_path "/observatory"
  @cookie_name "_codex_pooler_observatory_token"

  defmodule ErrorReader do
    @backend_detail_marker "observatory-backend-detail-#{System.unique_integer([:positive])}"

    def backend_detail_marker, do: @backend_detail_marker

    def read(_principal, _window) do
      {:error, %{kind: :backend_failure, detail: @backend_detail_marker}}
    end
  end

  test "disconnected mount keeps the loading state before the initial read" do
    {:ok, socket} = ObservatoryLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    assert socket.assigns.loading
    assert socket.assigns.observatory_state == :loading
    assert socket.assigns.observatory_report == nil
  end

  test "empty usage renders the authenticated safe boundary", %{conn: conn} do
    conn = put_locale(conn, "zh-CN")
    %{conn: conn, pool: pool, api_key: api_key, raw_key: raw_key} = authenticated_conn(conn)
    cookie_value = response_cookie_value(conn)

    {:ok, view, _html} = live(conn, @observatory_path)
    activate_initial_refresh(view)
    html = render(view)

    principal = :sys.get_state(view.pid).socket.assigns.dashboard_principal
    assert {:ok, _report} = Observatory.read(principal, "24h")
    assert :empty == :sys.get_state(view.pid).socket.assigns.observatory_state
    assert has_element?(view, "#observatory-toolbar")
    assert has_element?(view, "#observatory-principal", api_key.display_name)
    refute has_element?(view, "#observatory-key-prefix")
    assert has_element?(view, "#observatory-toolbar-controls")
    assert has_element?(view, "#observatory-window-24h[aria-pressed='true']")

    for window <- ~w(1h 5h 7d) do
      assert has_element?(view, "#observatory-window-#{window}[aria-pressed='false']")
    end

    assert has_element?(view, "#observatory-state-empty[role='status'][aria-live='polite']")
    refute has_element?(view, "#observatory-widgets")
    refute_sensitive_or_forbidden(html, raw_key, cookie_value, api_key, pool)
  end

  test "Chinese locale persists through usage refresh and presentation", %{conn: conn} do
    conn = put_locale(conn, "zh-CN")
    %{conn: conn, pool: pool, api_key: api_key} = authenticated_conn(conn)
    observed_at = DateTime.utc_now() |> DateTime.add(-1, :second) |> DateTime.truncate(:microsecond)

    request_fixture(%{pool: pool, api_key: api_key}, %{
      status: "succeeded",
      requested_model: "safe-zh-model",
      completed_at: observed_at
    })
    |> Ecto.Changeset.change(%{admitted_at: observed_at, completed_at: observed_at})
    |> Repo.update!()

    {:ok, view, _html} = live(conn, @observatory_path)
    activate_initial_refresh(view)

    assert has_element?(view, "#observatory-wordmark", "观测台")
    assert has_element?(view, "#observatory-outcomes-heading", "最近结果")
    assert has_element?(view, "[data-role='outcome-status']", "成功")
    assert has_element?(view, "#observatory-pause[aria-label='暂停自动刷新']")
  end

  test "seeded usage renders the dashboard and keeps controls coherent", %{conn: conn} do
    %{conn: conn, pool: pool, api_key: api_key, raw_key: raw_key} = authenticated_conn(conn)
    cookie_value = response_cookie_value(conn)

    model =
      model_fixture(pool, %{
        exposed_model_id: "safe-observatory-model",
        display_name: "safe-observatory-model"
      })

    observed_at =
      DateTime.utc_now()
      |> DateTime.add(-1, :second)
      |> DateTime.truncate(:microsecond)

    request =
      request_fixture(%{pool: pool, api_key: api_key}, %{
        model_id: model.id,
        requested_model: "safe-observatory-model",
        status: "succeeded",
        completed_at: observed_at
      })
      |> Ecto.Changeset.change(%{admitted_at: observed_at, completed_at: observed_at})
      |> Repo.update!()

    ledger_entry_fixture(request, %{
      model_id: model.id,
      input_tokens: 100,
      cached_input_tokens: 20,
      output_tokens: 40,
      total_tokens: 160,
      settled_cost_micros: 1_250_000,
      details: %{"pricing_status" => "priced"},
      occurred_at: observed_at
    })

    {:ok, view, _html} = live(conn, @observatory_path)
    activate_initial_refresh(view)
    html = render(view)
    expected_total_label = "160 tokens · $1.25"
    state = :sys.get_state(view.pid)
    traffic = state.socket.assigns.observatory_report.traffic
    chart_series = CodexPooler.JSON.decode!(traffic.chart.series)
    fallback_rows = traffic.fallback.rows

    assert :ready == state.socket.assigns.observatory_state
    assert has_element?(view, "#observatory-widgets")

    for selector <-
          ~w(#observatory-fact-success #observatory-fact-cache #observatory-fact-cost #observatory-fact-tokens #observatory-models #observatory-traffic #observatory-outcomes) do
      assert has_element?(view, selector)
    end

    assert has_element?(view, "[data-role='observatory-model-row']", "safe-observatory-model")
    assert has_element?(view, "#observatory-traffic-plot[phx-hook='ApexTimeSeriesChart']")
    assert traffic.total_label == expected_total_label
    assert traffic.fallback.total_label == expected_total_label
    assert traffic.total_label == traffic.fallback.total_label
    assert has_element?(view, "#observatory-traffic", expected_total_label)

    assert has_element?(
             view,
             "#observatory-traffic-fallback-total",
             "Total: #{expected_total_label}"
           )

    token_series = Enum.reject(chart_series, &(&1["name"] == "Cost"))
    cost_series = Enum.find(chart_series, &(&1["name"] == "Cost"))

    # Token columns are broken down by model and sum to the total-token
    # universe (160), with a settled-cost line ($1.25) on the second axis.
    assert Enum.any?(token_series, &(&1["name"] == "safe-observatory-model"))
    assert Enum.sum(Enum.flat_map(token_series, & &1["data"])) == 160
    assert Enum.sum(Enum.map(fallback_rows, & &1.total)) == 160
    assert Enum.sum(cost_series["data"]) == 1.25

    assert has_element?(
             view,
             "[data-role='observatory-outcome-row'][data-status='ok']",
             "safe-observatory-model"
           )

    assert has_element?(view, "[data-role='outcome-status'][data-status='ok']", "Succeeded")

    refute_sensitive_or_forbidden(html, raw_key, cookie_value, api_key, pool)

    for window <- ~w(1h 5h 24h 7d) do
      render_click(view, "select-window", %{"window" => window})
      ObservatoryControllerTestHelpers.await_async(view)
      assert has_element?(view, "#observatory-window-#{window}[aria-pressed='true']")
    end

    render_click(view, "select-window", %{"window" => "invalid"})
    assert has_element?(view, "#observatory-window-7d[aria-pressed='true']")

    render_click(view, "pause-refresh")
    assert has_element?(view, "#observatory-state-stale")
    assert has_element?(view, "#observatory-resume[aria-label='Resume auto-refresh']")

    render_click(view, "resume-refresh")
    ObservatoryControllerTestHelpers.await_async(view)
    assert has_element?(view, "#observatory-widgets")
    refute has_element?(view, "#observatory-state-stale")
    assert has_element?(view, "#observatory-pause[aria-label='Pause auto-refresh']")

    assert has_element?(
             view,
             "#observatory-traffic-mode-interval[aria-pressed='true'][phx-click*='chart:set-mode']"
           )

    assert has_element?(
             view,
             "#observatory-traffic-mode-cumulative[aria-pressed='false'][phx-click*='chart:set-mode']"
           )
  end

  test "a settled cost is not followed by a claim that it is not available", %{conn: conn} do
    %{conn: conn, pool: pool, api_key: api_key} = authenticated_conn(conn)
    settled_request(pool, api_key, %{settled_cost_micros: 1_250_000, details: %{"pricing_status" => "priced"}})

    {:ok, view, _html} = live(conn, @observatory_path)
    activate_initial_refresh(view)

    assert has_element?(view, "#observatory-fact-cost .observatory-kpi-value", "$1.25")
    assert has_element?(view, "#observatory-fact-cost .observatory-kpi-detail", "Settled usage cost")
    refute has_element?(view, "#observatory-fact-cost", "not available")
  end

  # Only a settlement carries an estimate: it was settled without usage or
  # without a price, so nothing is left to wait for.
  test "an estimated cost of a settled request does not promise a settlement", %{conn: conn} do
    %{conn: conn, pool: pool, api_key: api_key} = authenticated_conn(conn)
    settled_request(pool, api_key, %{usage_status: "usage_unknown", estimated_cost_micros: 300_000, details: %{"pricing_status" => "unavailable"}})

    {:ok, view, _html} = live(conn, @observatory_path)
    activate_initial_refresh(view)

    assert has_element?(view, "#observatory-fact-cost .observatory-kpi-detail", "+ $0.30 estimated")
    refute has_element?(view, "#observatory-fact-cost", "awaiting settlement")
  end

  test "reader errors render generic state copy", %{conn: conn} do
    %{conn: conn} = authenticated_conn(conn)
    previous = Application.fetch_env(:codex_pooler, :observatory_reader)
    Application.put_env(:codex_pooler, :observatory_reader, ErrorReader)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:codex_pooler, :observatory_reader, value)
        :error -> Application.delete_env(:codex_pooler, :observatory_reader)
      end
    end)

    {:ok, view, _html} = live(conn, @observatory_path)
    activate_initial_refresh(view)
    html = render(view)

    assert has_element?(view, "#observatory-state-error[role='status'][aria-live='polite']")
    assert html =~ "temporarily unavailable"
    refute html =~ ErrorReader.backend_detail_marker()
  end

  defp settled_request(pool, api_key, settlement) do
    observed_at = DateTime.utc_now() |> DateTime.add(-1, :second) |> DateTime.truncate(:microsecond)

    %{pool: pool, api_key: api_key}
    |> request_fixture(%{status: "succeeded"})
    |> Ecto.Changeset.change(%{admitted_at: observed_at, completed_at: observed_at})
    |> Repo.update!()
    |> ledger_entry_fixture(Map.put(settlement, :occurred_at, observed_at))
  end

  defp activate_initial_refresh(view) do
    render_hook(view, "observatory-refresh", %{"reason" => "initial"})
    ObservatoryControllerTestHelpers.await_async(view)
  end

  defp authenticated_conn(conn, pool \\ nil) do
    pool = pool || pool_fixture()
    %{api_key: api_key, raw_key: raw_key} = active_api_key_fixture(pool)
    api_key = enable_dashboard_access!(api_key)
    conn = get(conn, @login_path)

    conn =
      post(conn, @login_path, %{
        "observatory" => %{"api_key" => raw_key},
        "_csrf_token" => csrf_token_from(conn.resp_body)
      })

    %{conn: conn, pool: pool, api_key: api_key, raw_key: raw_key}
  end

  defp enable_dashboard_access!(api_key) do
    api_key
    |> APIKey.changeset(%{dashboard_access: true})
    |> Repo.update!()
  end

  defp response_cookie_value(conn), do: get_resp_cookies(conn)[@cookie_name][:value]

  defp csrf_token_from(html) do
    [_, token] = Regex.run(~r/name="_csrf_token"[^>]*value="([^"]+)"/, html)
    token
  end

  defp refute_sensitive_or_forbidden(html, raw_key, cookie_value, api_key, pool) do
    refute html =~ raw_key
    refute html =~ cookie_value
    refute html =~ to_string(api_key.id)
    refute html =~ to_string(pool.id)

    visible_text = html |> LazyHTML.from_fragment() |> LazyHTML.text()
    refute visible_text =~ ~r/\b(admin|Pool|upstream|operator)\b/i
  end
end
