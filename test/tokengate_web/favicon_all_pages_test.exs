defmodule TokengateWeb.FaviconAllPagesTest do
  @moduledoc """
  Proves the favicon is declared in `<head>` on EVERY HTML page TokenGate serves,
  by sweeping `Router.__routes__()` rather than trusting one layout (including
  non-root/error pages). Also sweeps 404 HTML responses explicitly.
  """
  use TokengateWeb.ConnCase, async: false

  import Plug.Conn, only: [get_resp_header: 2]

  alias Tokengate.{Accounts, Repo}
  alias TokengateWeb.Router

  @placeholder_uuid "00000000-0000-0000-0000-000000000000"

  defp icon_hrefs(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("link[rel='icon']")
    |> LazyHTML.attribute("href")
    |> List.wrap()
  end

  defp has_both_icons?(html) do
    hrefs = icon_hrefs(html)
    head_open = :binary.match(html, "<head")
    head_close = :binary.match(html, "</head>")

    in_head? =
      case {head_open, head_close} do
        {{head_pos, _}, {close_pos, _}} when head_pos < close_pos -> true
        _ -> false
      end

    in_head? and
      Enum.any?(hrefs, &(&1 =~ ~r{/favicon(-[a-f0-9]+)?\.ico})) and
      Enum.any?(hrefs, &(&1 =~ ~r{/favicon(-[a-f0-9]+)?\.svg}))
  end

  defp concrete_get_paths do
    Router.__routes__()
    |> Enum.filter(&(&1.verb == :get))
    |> Enum.map(fn r ->
      segs =
        r.path
        |> String.split("/", trim: true)
        |> Enum.reject(&String.starts_with?(&1, "*"))
        |> Enum.map(fn
          ":" <> _ -> @placeholder_uuid
          seg -> seg
        end)

      "/" <> Enum.join(segs, "/")
    end)
    |> Enum.uniq()
    |> Enum.reject(&String.starts_with?(&1, "/dev"))
  end

  defp probe_routes(conn, paths) do
    Enum.map(paths, fn path ->
      result =
        try do
          resp = get(recycle(conn), path)
          ct = resp |> get_resp_header("content-type") |> List.first() |> to_string()
          html? = String.starts_with?(ct, "text/html")

          cond do
            html? and resp.status == 200 ->
              {:html_200, path, has_both_icons?(resp.resp_body)}

            html? and resp.status >= 400 ->
              {:html_err, path, resp.status, has_both_icons?(resp.resp_body)}

            true ->
              {:other, path, resp.status}
          end
        rescue
          e -> {:raised, path, Exception.message(e) |> String.slice(0, 160)}
        catch
          kind, reason -> {:caught, path, kind, inspect(reason) |> String.slice(0, 120)}
        end

      result
    end)
  end

  defp summarize(rows) do
    %{
      total: length(rows),
      html_200: Enum.count(rows, &match?({:html_200, _, _}, &1)),
      html_200_missing_icon: for({:html_200, p, false} <- rows, do: p),
      html_err: Enum.count(rows, &match?({:html_err, _, _, _}, &1)),
      html_err_missing_icon: for({:html_err, p, st, false} <- rows, do: {st, p}),
      raised: for({:raised, p, msg} <- rows, do: {p, msg})
    }
  end

  test "every HTML page and HTML error response declares both favicons (anonymous + admin)" do
    u = System.unique_integer([:positive])

    {:ok, admin} =
      Accounts.register_user(%{
        email: "favicon-sweep-#{u}@example.com",
        name: "Favicon Admin",
        password: "favicon-pass-#{u}1",
        global_role: "admin"
      })

    admin =
      if admin.global_role == "admin" do
        admin
      else
        admin
        |> Ecto.Changeset.change(global_role: "admin")
        |> Repo.update!()
      end

    admin_conn =
      build_conn()
      |> post(~p"/login", %{email: admin.email, password: "favicon-pass-#{u}1"})
      |> recycle()

    paths = concrete_get_paths()

    anon_summary = paths |> then(&probe_routes(build_conn(), &1)) |> summarize()
    admin_summary = paths |> then(&probe_routes(admin_conn, &1)) |> summarize()

    out = System.tmp_dir!() |> Path.join("favicon_all_pages_sweep.txt")

    File.write!(
      out,
      inspect(%{anonymous: anon_summary, admin: admin_summary}, pretty: true, limit: :infinity)
    )

    IO.puts("FAVICON_SWEEP_OUT=#{out}")

    assert anon_summary.html_200 > 0
    assert anon_summary.html_200_missing_icon == []
    assert anon_summary.html_err_missing_icon == []

    assert admin_summary.html_200_missing_icon == []
    assert admin_summary.html_err_missing_icon == []

    # Explicit 404 HTML check outside render templates.
    not_found = get(build_conn(), "/definitely-missing-page-#{u}")
    assert not_found.status == 404
    assert has_both_icons?(not_found.resp_body)
  end
end
