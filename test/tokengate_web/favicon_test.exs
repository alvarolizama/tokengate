defmodule TokengateWeb.FaviconTest do
  @moduledoc """
  El favicon tiene que estar **servido**, no solo presente en disco: `Plug.Static`
  sirve únicamente lo que lista `static_paths/0`, y ese es el tipo de detalle que
  se rompe en silencio (el archivo queda en `priv/static`, la pestaña muestra el
  hueco y nadie lo nota hasta que un usuario lo reporta).

  Cubre las dos formas que referencia `root.html.heex` (SVG para navegadores
  modernos, ICO como alternativo) y que el layout las enlace.
  """

  use TokengateWeb.ConnCase, async: true

  test "el favicon SVG se sirve con su tipo", %{conn: conn} do
    conn = get(conn, "/favicon.svg")

    assert conn.status == 200
    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "image/svg+xml"
    assert conn.resp_body =~ "<svg"
  end

  test "el favicon ICO se sirve", %{conn: conn} do
    conn = get(conn, "/favicon.ico")

    assert conn.status == 200
    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "image"
  end

  test "el layout raíz enlaza los dos iconos", %{conn: conn} do
    # Con cero usuarios `/login` manda al onboarding del primer arranque; se
    # registra uno para poder renderizar el formulario y su `<head>`.
    u = System.unique_integer([:positive])

    {:ok, _user} =
      Tokengate.Accounts.register_user(%{
        "email" => "favicon-#{u}@example.com",
        "name" => "Favicon #{u}",
        "password" => "favicon-secret-#{u}1"
      })

    html = conn |> get(~p"/login") |> html_response(200)

    assert html =~ ~s(rel="icon")
    assert html =~ "/favicon.svg"
    assert html =~ "/favicon.ico"
  end

  test "Plug.Static sirve el nombre con digest que el manifest pone en el HTML" do
    # En prod `~p` reescribe el href al nombre con digest del manifest
    # (`/favicon-<md5>.ico`), y `only/1` compara el nombre EXACTO: el archivo
    # existe en priv/static pero Plug.Static lo rechazaba y el navegador se
    # quedaba sin icono. `only_matching/1` lo sirve por prefijo.
    dir = Path.join(System.tmp_dir!(), "tokengate-static-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "favicon-400a43e5ae83069ed393ea3aa0ec49b5.ico"), "ico")
    on_exit(fn -> File.rm_rf!(dir) end)

    opts = [at: "/", from: dir, only: TokengateWeb.static_paths()]
    digested = "/favicon-400a43e5ae83069ed393ea3aa0ec49b5.ico"

    denied =
      Phoenix.ConnTest.build_conn(:get, digested) |> Plug.Static.call(Plug.Static.init(opts))

    # Plug.Static no responde: deja el conn en paz para que el router dé 404.
    assert denied.state == :unset

    served =
      Phoenix.ConnTest.build_conn(:get, digested)
      |> Plug.Static.call(
        Plug.Static.init(opts ++ [only_matching: TokengateWeb.static_prefixes()])
      )

    assert served.status == 200
    assert served.resp_body == "ico"
  end

  test "el endpoint pasa only_matching con los prefijos de los archivos de la raíz" do
    endpoint = File.read!("lib/tokengate_web/endpoint.ex")

    assert endpoint =~ "only_matching: TokengateWeb.static_prefixes()",
           "el Plug.Static del endpoint perdió `only_matching`: el favicon con digest " <>
             "del manifest vuelve a dar 403 en prod"
  end
end
