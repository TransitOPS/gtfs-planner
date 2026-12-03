defmodule GtfsPlannerWeb.Router do
  use GtfsPlannerWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {GtfsPlannerWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_user
  end

  pipeline :redirect_if_user_is_authenticated do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {GtfsPlannerWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_user
    plug :redirect_if_user_is_authenticated_pl
  end

  pipeline :require_authenticated_user do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {GtfsPlannerWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_user
    plug :require_authenticated_user_pl
  end

  pipeline :browser_organization do
    plug GtfsPlannerWeb.Plugs.AssignBrowserOrganization
  end

  pipeline :require_gtfs_editor do
    plug :ensure_gtfs_editor
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", GtfsPlannerWeb do
    pipe_through :api

    get "/health", HealthController, :index
  end

  scope "/", GtfsPlannerWeb do
    pipe_through [:browser, :redirect_if_user_is_authenticated]

    post "/users/log_in", UserSessionController, :create

    live_session :redirect_if_user_is_authenticated,
      on_mount: [{GtfsPlannerWeb.UserAuth, :redirect_if_user_is_authenticated}] do
      live "/first", FirstAdminLive, :index
      live "/users/log_in", UserLoginLive, :new
      live "/users/reset_password", UserForgotPasswordLive, :new
      live "/users/reset_password/:token", UserResetPasswordLive, :edit
      live "/users/confirm/:token", UserConfirmationLive, :edit
      live "/users/accept_invite/:token", UserAcceptInviteLive, :edit
    end
  end

  scope "/", GtfsPlannerWeb do
    pipe_through [:browser, :require_authenticated_user, :browser_organization]

    delete "/users/log_out", UserSessionController, :delete
    get "/users/settings/confirm_email/:token", UserSettingsController, :confirm_email
    post "/users/update_password", UserSessionController, :update_password
    get "/map/tiles/:style/:z/:x/:y", MapTilesController, :show
    get "/map/buildings", MapBuildingsController, :index

    live_session :require_authenticated_user_account,
      on_mount: [
        {GtfsPlannerWeb.UserAuth, :ensure_authenticated},
        {GtfsPlannerWeb.AssignOrganization, :optional}
      ] do
      live "/", DashboardLive, :index
      live "/users/settings", UserSettingsLive, :edit
    end

    live_session :require_authenticated_user_design,
      on_mount: [{GtfsPlannerWeb.UserAuth, :ensure_authenticated}] do
      live "/design", Design.DesignSystemLive, :index
      live "/design/:page", Design.DesignSystemLive, :show
    end
  end

  scope "/admin", GtfsPlannerWeb do
    pipe_through [:browser, :require_authenticated_user, :browser_organization]

    live_session :require_authenticated_user_and_org,
      on_mount: [
        {GtfsPlannerWeb.UserAuth, :ensure_authenticated},
        GtfsPlannerWeb.AssignOrganization
      ] do
      # Admin routes (pathways_studio_admin role required)
      live "/users", Admin.UsersLive, :index
      live "/users/invite", Admin.UsersLive, :invite
      live "/users/organization-settings", Admin.UsersLive, :organization_settings
    end
  end

  scope "/admin/organizations", GtfsPlannerWeb do
    pipe_through [:browser, :require_authenticated_user, :browser_organization]

    live_session :administrator_only,
      on_mount: [
        {GtfsPlannerWeb.UserAuth, :ensure_authenticated},
        {GtfsPlannerWeb.EnsureRole, :require_system_administrator}
      ] do
      # Organization management routes (administrator role required)
      live "/", Admin.OrganizationsLive, :index
      live "/new", Admin.OrganizationsLive, :new
      live "/:org_id", Admin.OrganizationsLive, :show
      live "/:org_id/edit", Admin.OrganizationsLive, :edit
      live "/:org_id/invite", Admin.OrganizationsLive, :invite
    end
  end

  # Alerts belongs to the organization, so its routes carry no version. The
  # editor's two entry points share one LiveView, because the editor is one
  # frame: `new` writes no row until the first answer, and `edit` is where that
  # answer navigates to. `new` and `settings` are declared before the
  # `:alert_id` segment so neither literal is ever read as an alert ID.
  scope "/alerts", GtfsPlannerWeb do
    pipe_through [:browser, :require_authenticated_user, :browser_organization]

    live_session :organization_alerts,
      on_mount: [
        {GtfsPlannerWeb.UserAuth, :ensure_authenticated},
        {GtfsPlannerWeb.AssignOrganization, :organization_required}
      ] do
      live "/", Gtfs.AlertsLive, :index
      live "/new", Gtfs.AlertEditorLive, :new
      # Message scripts and writing guidelines are the organization's alert
      # wording, read by every version's alert editor.
      live "/settings", Gtfs.AlertSettingsLive, :index
      live "/:alert_id", Gtfs.AlertEditorLive, :edit
    end
  end

  # The organization's published feeds belong to the organization, not to a
  # version: their permanent addresses and what each one serves are the same
  # whoever is editing which version, so this route carries no version and works
  # for an organization that has none. It reads the application's own rows only.
  scope "/settings", GtfsPlannerWeb do
    pipe_through [:browser, :require_authenticated_user, :browser_organization]

    live_session :organization_published_feeds,
      on_mount: [
        {GtfsPlannerWeb.UserAuth, :ensure_authenticated},
        {GtfsPlannerWeb.AssignOrganization, :organization_required}
      ] do
      live "/published-feeds", Gtfs.FeedPublicationLive, :index
    end
  end

  # The versioned Alerts paths this package moved out of `/gtfs/:version`. They
  # authenticate and re-check the version against the reader's organization
  # before redirecting, so an old bookmark lands on the organization page it now
  # belongs to and a version of another tenant is refused.
  scope "/gtfs/:version", GtfsPlannerWeb do
    pipe_through [:browser, :require_authenticated_user, :browser_organization]

    get "/alerts", Gtfs.AlertsRedirectController, :index
    get "/alerts/new", Gtfs.AlertsRedirectController, :new
    get "/alerts/:alert_id", Gtfs.AlertsRedirectController, :edit
    get "/settings/alerts", Gtfs.AlertsRedirectController, :settings
  end

  scope "/gtfs/:version", GtfsPlannerWeb do
    pipe_through [:browser, :require_authenticated_user, :browser_organization]

    live_session :gtfs_routes,
      on_mount: [
        {GtfsPlannerWeb.UserAuth, :ensure_authenticated},
        GtfsPlannerWeb.AssignOrganization,
        GtfsPlannerWeb.AssignGtfsVersion
      ] do
      # GTFS routes (viewer or editor roles required)
      live "/routes", Gtfs.RoutesLive, :index
      # Transfers is the Routes area's second tab, beside the routes list.
      live "/transfers", Gtfs.TransfersLive, :index
      live "/calendars", Gtfs.CalendarsLive, :index
      # Calendar detail carries its service ID as a query parameter, so imported
      # IDs containing slashes, percent signs, spaces or the words new/show can
      # never collide with a path segment.
      live "/calendars/new", Gtfs.CalendarLive, :new
      live "/calendars/show", Gtfs.CalendarLive, :show
      live "/routes/:route_id", Gtfs.RouteDetailLive, :details
      live "/routes/:route_id/patterns", Gtfs.RoutePatternLive, :index
      live "/routes/:route_id/patterns/new", Gtfs.RoutePatternLive, :new

      # Compare patterns carries its whole selection in query params (`R11`), so
      # it must be declared before the pattern show route, which would otherwise
      # capture "compare" as a pattern ID.
      live "/routes/:route_id/patterns/compare", Gtfs.RoutePatternCompareLive, :compare
      live "/routes/:route_id/patterns/:route_pattern_id", Gtfs.RoutePatternLive, :show
      live "/routes/:route_id/schedules", Gtfs.RouteSchedulesLive, :index
      live "/routes/:route_id/schedules/paste", Gtfs.TimetablePasteLive, :new
      live "/stops", Gtfs.StopsLive, :index
      # The Map view is the same page at its second route. It must be declared
      # before the stop show route, which would otherwise capture "map" as a
      # stop ID.
      live "/stops/map", Gtfs.StopsMapLive, :index
      live "/stops/:stop_id", Gtfs.StopDetailLive, :show
      live "/stops/:stop_id/diagram", Gtfs.StationDiagramLive, :index
      live "/stops/:stop_id/report", Gtfs.StationReport2Live, :index
      live "/stops/:stop_id/report/accessibility", Gtfs.StationAccessibilityLive, :index
      live "/stops/:stop_id/reachability", Gtfs.StationReachabilityLive, :index
      live "/stops/:stop_id/evolutions", Gtfs.PathwayEvolutionsLive, :index
      # The moment access preview is the same LiveView at its second route, so
      # the two Evolutions views share one mounted station and one socket. Its
      # own `?date`/`?time` params name the service moment to check.
      live "/stops/:stop_id/evolutions/access", Gtfs.PathwayEvolutionsLive, :access
      # Operations area: Blocks, Runs and Rosters are the three tabs, and each is
      # a real page.
      live "/blocks", Gtfs.BlocksLive, :index
      live "/runs", Gtfs.RunsLive, :index
      # The TODS generator is reached from the account menu rather than from a task
      # area of its own, and it belongs to the selected version: it builds fictional
      # Blocks, Runs and Rosters into that version from that version's schedule.
      live "/tods-generator", Gtfs.TodsGeneratorLive, :index
      # The organization-wide Garages and Fleet pages live in Settings, where the
      # version in the URL is navigation context and selects the stop IDs the
      # garage conflict notice compares.
      live "/rosters", Gtfs.RostersLive, :index
      # Flex has no area bar of its own in the architecture's groups. The list is
      # the Flex workspace's landing surface; a service page is its child route,
      # and the area editor is that page's own action rather than a route of its
      # own, so its draft survives the patch (CR-8).
      live "/flex", Gtfs.FlexLive, :index
      live "/flex/:service", Gtfs.FlexServiceLive, :show
      live "/flex/:service/area", Gtfs.FlexServiceLive, :area
      # Settings holds the version's rarely changed configuration, including its
      # organization-level group. Feed details and Agencies are version-scoped
      # pages; Export defaults, Garages and Fleet hold organization-wide settings
      # under the All versions group, where the version in their URL is
      # navigation context, as the pages themselves ignore it. Their literal
      # routes are declared ahead of the section route so they are never read as
      # slugs, and there is no redirect from the Blocks paths they used before.
      live "/settings", Gtfs.SettingsLive, :index
      live "/settings/feed-details", Gtfs.FeedDetailsLive, :index
      live "/settings/agencies", Gtfs.AgenciesLive, :index
      live "/settings/export-defaults", Gtfs.ExportDefaultsLive, :index
      live "/settings/garages", Gtfs.GaragesLive, :index
      live "/settings/fleet", Gtfs.FleetLive, :index
      # The Fares section is two LiveViews. The fare editor shell owns Prices,
      # Where fares apply, Transfers and Checks; the Fare zones workspace keeps
      # the Zones tab, whose map, selection and assignment review spec 21 built.
      # The shared tab strip navigates between them, so each tab is its own path
      # and a tab change is a real navigation rather than a patch of one
      # LiveView's query state. They are literal paths declared ahead of the
      # section route, so neither "fares" nor its child segments can be read as a
      # section slug.
      live "/settings/fares", Gtfs.FareEditorLive, :prices
      live "/settings/fares/where", Gtfs.FareEditorLive, :where
      live "/settings/fares/transfers", Gtfs.FareEditorLive, :transfers
      live "/settings/fares/zones", Gtfs.FaresLive, :zones
      live "/settings/fares/checks", Gtfs.FareEditorLive, :checks
      # The retired Fare rules path. Fare rules are edited on Where fares apply,
      # so the action navigates there rather than rendering a tab of its own.
      live "/settings/fares/rules", Gtfs.FareEditorLive, :rules
      live "/settings/:section", Gtfs.SettingsLive, :section
      live "/import", Gtfs.ImportLive, :index
      live "/export", Gtfs.ExportLive, :index
      live "/validation/:validation_id", Gtfs.ValidationResultLive, :show
      live "/station-reachability/:validation_id", Gtfs.StationReachabilityResultLive, :show
    end
  end

  scope "/gtfs", GtfsPlannerWeb do
    pipe_through [
      :browser,
      :require_authenticated_user,
      :browser_organization,
      :require_gtfs_editor
    ]

    get "/:version/export-runs/:run_id/download", GtfsExportDownloadController, :show
    # The map line a pattern or a whole route is drawn from, as a downloadable
    # file. `?pattern=` names one pattern or `all`, and `?format=` chooses
    # `geojson` or `kml`; anything else is the same plain 404.
    get "/:version/routes/:route_id/map-lines", MapLineDownloadController, :show
  end

  # -- Companion API pipelines --------------------------------------------------

  pipeline :api_cors do
    plug :accepts, ["json"]
    plug GtfsPlannerWeb.Plugs.CORS
  end

  pipeline :api_session do
    plug :accepts, ["json"]
    plug GtfsPlannerWeb.Plugs.CORS
    plug GtfsPlannerWeb.Plugs.VerifyApiSession
    plug GtfsPlannerWeb.Plugs.AssignApiOrganization
  end

  pipeline :api_editor do
    plug GtfsPlannerWeb.Plugs.RequireApiEditor
  end

  # -- Companion API routes ----------------------------------------------------

  # CORS preflight — must be before authenticated routes
  scope "/api/v1" do
    pipe_through :api_cors

    options "/*path", GtfsPlannerWeb.Api.V1.FallbackController, :preflight
  end

  # Public API routes (no auth required)
  scope "/api/v1", GtfsPlannerWeb.Api.V1 do
    pipe_through :api_cors

    post "/auth/login", AuthController, :login
  end

  # Protected API routes (auth required)
  scope "/api/v1", GtfsPlannerWeb.Api.V1 do
    pipe_through :api_session

    delete "/auth/session", AuthController, :logout

    get "/versions", VersionController, :index
    get "/versions/:version_id/stations", StationController, :index
    get "/versions/:version_id/stations/:station_id/bundle", StationController, :bundle

    post "/versions/:version_id/pathways-exports", PathwaysExportController, :create

    get "/versions/:version_id/pathways-exports/:export_id", PathwaysExportController, :show

    get "/versions/:version_id/pathways-exports/:export_id/download",
        PathwaysExportController,
        :download
  end

  # Companion API writes require the role on the membership selected by the
  # preceding API session pipeline. Reads above remain available to all members.
  scope "/api/v1", GtfsPlannerWeb.Api.V1 do
    pipe_through [:api_session, :api_editor]

    post "/versions/:version_id/stations/:station_id/sync", SyncController, :create

    post "/versions/:version_id/stations/:station_id/journal-photos",
         JournalPhotoController,
         :create

    post "/versions/:version_id/stations/:station_id/station-uploads/presign",
         StationUploadController,
         :presign

    post "/versions/:version_id/stations/:station_id/station-uploads/:id/complete",
         StationUploadController,
         :complete
  end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:gtfs_planner, :dev_routes) do
    # If you want to use LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: GtfsPlannerWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  # Private plug wrapper functions for external modules
  defp fetch_current_user(conn, opts), do: GtfsPlannerWeb.UserAuth.fetch_current_user(conn, opts)

  defp redirect_if_user_is_authenticated_pl(conn, opts),
    do: GtfsPlannerWeb.UserAuth.redirect_if_user_is_authenticated(conn, opts)

  defp require_authenticated_user_pl(conn, opts),
    do: GtfsPlannerWeb.UserAuth.require_authenticated_user(conn, opts)

  defp ensure_gtfs_editor(conn, _opts),
    do: GtfsPlannerWeb.EnsureRole.ensure_role(conn, :pathways_studio_editor)
end
