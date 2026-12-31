defmodule TokengateWeb.ErrorHTML do
  @moduledoc """
  This module is invoked by your endpoint in case of errors on HTML requests.

  Renders a minimal HTML document with TokenGate's favicon links so error pages
  (404, 500, etc.) also show the tab icon instead of a bare text body without a
  `<head>`. JSON requests are handled by `TokengateWeb.ErrorJSON`.
  """
  use TokengateWeb, :html

  def render(template, assigns) do
    message = Phoenix.Controller.status_message_from_template(template)
    assigns = assigns |> Map.new() |> Map.put(:message, message)

    ~H"""
    <!DOCTYPE html>
    <html lang={TokengateWeb.Gettext.current_locale()}>
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>{@message} · TokenGate</title>
        <link rel="icon" href={~p"/favicon.ico"} sizes="32x32" />
        <link rel="icon" type="image/svg+xml" href={~p"/favicon.svg"} />
      </head>
      <body>
        <h1>{@message}</h1>
      </body>
    </html>
    """
  end
end
