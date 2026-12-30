defmodule CodexPooler.Repo.Migrations.AddFiveHourUsageCapToUpstreamIdentities do
  use Ecto.Migration

  def change do
    alter table(:upstream_identities) do
      add :five_hour_usage_cap_percent, :integer
    end

    create constraint(:upstream_identities, :upstream_identities_five_hour_usage_cap_percent_check, check: "five_hour_usage_cap_percent IS NULL OR five_hour_usage_cap_percent BETWEEN 1 AND 99")
  end
end
