defmodule TokengateWeb.ErrorHTMLTest do
  use TokengateWeb.ConnCase, async: true

  # Bring render_to_string/4 for testing custom views
  import Phoenix.Template, only: [render_to_string: 4]

  test "renders 404.html with status message and favicon" do
    html = render_to_string(TokengateWeb.ErrorHTML, "404", "html", [])
    assert html =~ "Not Found"
    assert html =~ "/favicon.ico"
    assert html =~ "/favicon.svg"
  end

  test "renders 500.html with status message and favicon" do
    html = render_to_string(TokengateWeb.ErrorHTML, "500", "html", [])
    assert html =~ "Internal Server Error"
    assert html =~ "/favicon.ico"
    assert html =~ "/favicon.svg"
  end
end
