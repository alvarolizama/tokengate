defmodule Tokengate.Proxy.PromptOptimizerTest do
  @moduledoc """
  Tests for Tokengate.Proxy.PromptOptimizer — pure message-list transforms
  applied before forwarding the request to the upstream provider.
  """

  use ExUnit.Case, async: true
  alias Tokengate.Proxy.PromptOptimizer

  describe "stable_prefix/1" do
    test "lista vacía devuelve lista vacía" do
      assert PromptOptimizer.stable_prefix([]) == []
    end

    test "sin system messages el orden se preserva" do
      messages = [
        %{"role" => "user", "content" => "hola"},
        %{"role" => "assistant", "content" => "qué tal"},
        %{"role" => "user", "content" => "adiós"}
      ]

      assert PromptOptimizer.stable_prefix(messages) == messages
    end

    test "mueve los system messages al frente en su orden relativo" do
      messages = [
        %{"role" => "user", "content" => "u1"},
        %{"role" => "system", "content" => "S1"},
        %{"role" => "assistant", "content" => "a1"},
        %{"role" => "system", "content" => "S2"},
        %{"role" => "user", "content" => "u2"}
      ]

      assert PromptOptimizer.stable_prefix(messages) == [
               %{"role" => "system", "content" => "S1"},
               %{"role" => "system", "content" => "S2"},
               %{"role" => "user", "content" => "u1"},
               %{"role" => "assistant", "content" => "a1"},
               %{"role" => "user", "content" => "u2"}
             ]
    end

    test "deduplica system messages con content idéntico, conservando el primero" do
      messages = [
        %{"role" => "system", "content" => "regla"},
        %{"role" => "user", "content" => "u1"},
        %{"role" => "system", "content" => "regla"},
        %{"role" => "system", "content" => "otra"},
        %{"role" => "system", "content" => "regla"}
      ]

      assert PromptOptimizer.stable_prefix(messages) == [
               %{"role" => "system", "content" => "regla"},
               %{"role" => "system", "content" => "otra"},
               %{"role" => "user", "content" => "u1"}
             ]
    end

    test "no deduplica mensajes no-system aunque tengan content idéntico" do
      messages = [
        %{"role" => "user", "content" => "hola"},
        %{"role" => "user", "content" => "hola"},
        %{"role" => "assistant", "content" => "hola"}
      ]

      assert PromptOptimizer.stable_prefix(messages) == messages
    end

    test "preserva el orden relativo entre mensajes no-system" do
      messages = [
        %{"role" => "system", "content" => "S"},
        %{"role" => "user", "content" => "u1"},
        %{"role" => "assistant", "content" => "a1"},
        %{"role" => "user", "content" => "u2"},
        %{"role" => "assistant", "content" => "a2"}
      ]

      assert PromptOptimizer.stable_prefix(messages) == [
               %{"role" => "system", "content" => "S"},
               %{"role" => "user", "content" => "u1"},
               %{"role" => "assistant", "content" => "a1"},
               %{"role" => "user", "content" => "u2"},
               %{"role" => "assistant", "content" => "a2"}
             ]
    end

    test "content no-string se queda intacto y participa del orden por posición" do
      vision_parts = [
        %{"type" => "text", "text" => "qué ves"},
        %{"type" => "image_url", "image_url" => %{"url" => "https://x/y.png"}}
      ]

      messages = [
        %{"role" => "user", "content" => "primero"},
        %{"role" => "user", "content" => vision_parts},
        %{"role" => "system", "content" => "S"}
      ]

      assert PromptOptimizer.stable_prefix(messages) == [
               %{"role" => "system", "content" => "S"},
               %{"role" => "user", "content" => "primero"},
               %{"role" => "user", "content" => vision_parts}
             ]
    end

    test "system messages con keys faltantes o content nil no rompen" do
      messages = [
        %{"role" => "user", "content" => "u1"},
        %{"role" => "system"},
        %{"role" => "system", "content" => nil}
      ]

      assert PromptOptimizer.stable_prefix(messages) == [
               %{"role" => "system"},
               %{"role" => "system", "content" => nil},
               %{"role" => "user", "content" => "u1"}
             ]
    end

    test "system messages con content genuinamente distinto no colapsan" do
      messages = [
        %{"role" => "user", "content" => "u1"},
        %{"role" => "system", "content" => "regla uno"},
        %{"role" => "assistant", "content" => "a1"},
        %{"role" => "system", "content" => "regla dos"},
        %{"role" => "user", "content" => "u2"},
        %{"role" => "system", "content" => "regla tres"}
      ]

      assert PromptOptimizer.stable_prefix(messages) == [
               %{"role" => "system", "content" => "regla uno"},
               %{"role" => "system", "content" => "regla dos"},
               %{"role" => "system", "content" => "regla tres"},
               %{"role" => "user", "content" => "u1"},
               %{"role" => "assistant", "content" => "a1"},
               %{"role" => "user", "content" => "u2"}
             ]
    end
  end

  describe "lazy_cleanup/1" do
    test "lista vacía devuelve lista vacía" do
      assert PromptOptimizer.lazy_cleanup([]) == []
    end

    test "deduplica tool messages consecutivos con content idéntico" do
      messages = [
        %{"role" => "tool", "content" => "result"},
        %{"role" => "tool", "content" => "result"},
        %{"role" => "tool", "content" => "result"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == [
               %{"role" => "tool", "content" => "result"}
             ]
    end

    test "deduplica tool consecutivos solo si responden al MISMO tool_call_id" do
      # Dos tool_calls en paralelo en un mismo turno: cada respuesta trae su id.
      # Mismo content, ids distintos → son dos resultados reales, no un duplicado.
      messages = [
        %{"role" => "tool", "tool_call_id" => "call_1", "content" => "no matches"},
        %{"role" => "tool", "tool_call_id" => "call_2", "content" => "no matches"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == messages
    end

    test "deduplica tool consecutivos con el mismo tool_call_id y el mismo content" do
      messages = [
        %{"role" => "tool", "tool_call_id" => "call_1", "content" => "result"},
        %{"role" => "tool", "tool_call_id" => "call_1", "content" => "result"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == [
               %{"role" => "tool", "tool_call_id" => "call_1", "content" => "result"}
             ]
    end

    test "tool consecutivos con el mismo tool_call_id pero content distinto no se deduplican" do
      messages = [
        %{"role" => "tool", "tool_call_id" => "call_1", "content" => "a"},
        %{"role" => "tool", "tool_call_id" => "call_1", "content" => "b"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == messages
    end

    test "no deduplica tool messages no consecutivos aunque compartan content" do
      messages = [
        %{"role" => "tool", "content" => "same"},
        %{"role" => "user", "content" => "intermedio"},
        %{"role" => "tool", "content" => "same"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == messages
    end

    test "no deduplica tool messages con content distinto" do
      messages = [
        %{"role" => "tool", "content" => "a"},
        %{"role" => "tool", "content" => "b"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == messages
    end

    test "no deduplica otros roles aunque sean consecutivos con idéntico content" do
      messages = [
        %{"role" => "user", "content" => "x"},
        %{"role" => "user", "content" => "x"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == messages
    end

    test "trunca content de tool por encima del budget conservando cabeza y cola" do
      content = String.duplicate("a", 400) <> "COLETA"

      assert [%{"role" => "tool", "content" => trimmed}] =
               PromptOptimizer.lazy_cleanup([%{"role" => "tool", "content" => content}],
                 max_tool_content: 100
               )

      # 60% del budget como cabeza (60 chars), 40% como cola (40 chars).
      assert String.starts_with?(trimmed, String.duplicate("a", 60))
      assert String.ends_with?(trimmed, "COLETA")
      # 406 chars - 60 de cabeza - 40 de cola = 306 omitidos, y lo dice.
      assert trimmed =~ "[... 306 chars omitted ...]"
      # El budget se respeta: 100 chars + el marcador, no más.
      assert String.length(trimmed) == 100 + String.length("\n[... 306 chars omitted ...]\n")
    end

    test "no trunca content de tool de exactamente el budget" do
      content = String.duplicate("x", 100)

      assert PromptOptimizer.lazy_cleanup([%{"role" => "tool", "content" => content}],
               max_tool_content: 100
             ) == [%{"role" => "tool", "content" => content}]
    end

    test "nunca trunca user, system ni assistant aunque se pasen del budget" do
      long = String.duplicate("z", 500)

      messages = [
        %{"role" => "system", "content" => long},
        %{"role" => "user", "content" => long},
        %{"role" => "assistant", "content" => long}
      ]

      assert PromptOptimizer.lazy_cleanup(messages, max_tool_content: 100) == messages
    end

    test "truncado en frontera multi-byte no produce UTF-8 inválido" do
      # El corte de cabeza (60 chars) cae justo después de "é": con offset de
      # bytes quedaría un lead byte colgante (0xC3) y Jason.encode! reventaría
      # con "invalid byte".
      content = String.duplicate("a", 59) <> "é" <> String.duplicate("a", 100)

      assert [%{"role" => "tool", "content" => trimmed}] =
               PromptOptimizer.lazy_cleanup([%{"role" => "tool", "content" => content}],
                 max_tool_content: 100
               )

      assert String.valid?(trimmed)
      # "é" sobrevive intacto en la frontera de corte.
      assert String.starts_with?(trimmed, String.duplicate("a", 59) <> "é")
      assert trimmed |> String.contains?("chars omitted")
      # Re-codificable a JSON sin error (regresión del bug en producción).
      assert Jason.encode!([trimmed])
    end

    test "el budget por default viene de la app env :prompt_max_tool_content" do
      content = String.duplicate("x", 300)
      previous = Application.get_env(:tokengate, :prompt_max_tool_content)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:tokengate, :prompt_max_tool_content, previous),
          else: Application.delete_env(:tokengate, :prompt_max_tool_content)
      end)

      Application.put_env(:tokengate, :prompt_max_tool_content, 100)

      assert [%{"content" => trimmed}] =
               PromptOptimizer.lazy_cleanup([%{"role" => "tool", "content" => content}])

      assert trimmed =~ "200 chars omitted"
    end

    test "colapsa 3+ newlines a exactamente 2" do
      messages = [
        %{"role" => "user", "content" => "a\n\n\nb\n\n\n\n\nc"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == [
               %{"role" => "user", "content" => "a\n\nb\n\nc"}
             ]
    end

    test "respeta newlines simples y dobles" do
      messages = [
        %{"role" => "user", "content" => "línea 1\nlínea 2\n\nlínea 3"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == [
               %{"role" => "user", "content" => "línea 1\nlínea 2\n\nlínea 3"}
             ]
    end

    test "trim de whitespace al inicio y al final" do
      messages = [
        %{"role" => "user", "content" => "   \n  hola\t \n"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == [
               %{"role" => "user", "content" => "hola"}
             ]
    end

    test "no toca contenido no-string (list, map, nil)" do
      vision_parts = [
        %{"type" => "text", "text" => "  mira   "},
        %{"type" => "image_url", "image_url" => %{"url" => "https://x/y.png"}}
      ]

      nested = %{"nested" => "value with\n\n\n\n multiple newlines  "}

      messages = [
        %{"role" => "user", "content" => vision_parts},
        %{"role" => "user", "content" => nested},
        %{"role" => "user", "content" => nil}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == messages
    end

    test "preserva el orden de los mensajes" do
      messages = [
        %{"role" => "system", "content" => "  S  "},
        %{"role" => "user", "content" => "u1"},
        %{"role" => "tool", "content" => "t1"},
        %{"role" => "tool", "content" => "t1"},
        %{"role" => "assistant", "content" => "a1"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == [
               %{"role" => "system", "content" => "S"},
               %{"role" => "user", "content" => "u1"},
               %{"role" => "tool", "content" => "t1"},
               %{"role" => "assistant", "content" => "a1"}
             ]
    end

    test "mensajes sin la key content se devuelven sin tocar" do
      message = %{"role" => "user"}
      assert PromptOptimizer.lazy_cleanup([message]) == [message]
    end

    test "tool message con content no-string no se deduplica" do
      vision_parts = [%{"type" => "text", "text" => "x"}]

      messages = [
        %{"role" => "tool", "content" => vision_parts},
        %{"role" => "tool", "content" => vision_parts}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == messages
    end

    test "content no-string (list, map, nil) se devuelve completamente intacto" do
      vision_parts = [
        %{"type" => "text", "text" => "  mira   "},
        %{"type" => "image_url", "image_url" => %{"url" => "https://x/y.png"}}
      ]

      nested = %{"nested" => "value with\n\n\n\n multiple newlines  "}

      messages = [
        %{"role" => "user", "content" => vision_parts},
        %{"role" => "user", "content" => nested},
        %{"role" => "user", "content" => nil}
      ]

      # Cada content no-string pasa por la función sin alterarse en absoluto.
      assert PromptOptimizer.lazy_cleanup(messages) == messages

      assert PromptOptimizer.lazy_cleanup([%{"role" => "user", "content" => vision_parts}]) ==
               [%{"role" => "user", "content" => vision_parts}]

      assert PromptOptimizer.lazy_cleanup([%{"role" => "user", "content" => nested}]) ==
               [%{"role" => "user", "content" => nested}]

      assert PromptOptimizer.lazy_cleanup([%{"role" => "user", "content" => nil}]) ==
               [%{"role" => "user", "content" => nil}]
    end

    test "newlines simples y dobles no se colapsan (sólo 3+)" do
      messages = [
        # Un solo \n entre líneas: se preserva.
        %{"role" => "user", "content" => "línea 1\nlínea 2"},
        # \n\n (doble) como separador de párrafo: se preserva.
        %{"role" => "user", "content" => "párrafo 1\n\npárrafo 2"}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == messages
    end

    test "trim de whitespace al inicio y al final del string content" do
      # Tabs, espacios y newlines al principio y al final se eliminan.
      messages = [
        %{"role" => "user", "content" => "  hola"},
        %{"role" => "user", "content" => "\thola\t"},
        %{"role" => "user", "content" => "\n\n  hola mundo  \n\n"},
        %{"role" => "user", "content" => "   hola   "}
      ]

      assert PromptOptimizer.lazy_cleanup(messages) == [
               %{"role" => "user", "content" => "hola"},
               %{"role" => "user", "content" => "hola"},
               %{"role" => "user", "content" => "hola mundo"},
               %{"role" => "user", "content" => "hola"}
             ]
    end

    test "tool messages no consecutivos con el mismo content NO se deduplican" do
      messages = [
        %{"role" => "tool", "content" => "same"},
        %{"role" => "tool", "content" => "same"},
        # Mensaje no-tool entremedias: rompe la consecutividad.
        %{"role" => "user", "content" => "intermedio"},
        # Vuelve a aparecer el mismo content: NO debe deduplicarse con los anteriores.
        %{"role" => "tool", "content" => "same"},
        %{"role" => "tool", "content" => "same"}
      ]

      result = PromptOptimizer.lazy_cleanup(messages)

      assert result == [
               %{"role" => "tool", "content" => "same"},
               %{"role" => "user", "content" => "intermedio"},
               %{"role" => "tool", "content" => "same"}
             ]
    end
  end

  describe "stable_prefix + lazy_cleanup" do
    test "el pipeline combinado produce el resultado esperado" do
      long = String.duplicate("a", 40_001)

      messages = [
        %{"role" => "user", "content" => "u1"},
        %{"role" => "system", "content" => "  S  "},
        %{"role" => "system", "content" => "S"},
        %{"role" => "tool", "content" => "t1"},
        %{"role" => "tool", "content" => "t1"},
        %{"role" => "user", "content" => "u2\n\n\n\n"},
        %{"role" => "user", "content" => long}
      ]

      result =
        messages
        |> PromptOptimizer.stable_prefix()
        |> PromptOptimizer.lazy_cleanup()

      expected = [
        %{"role" => "system", "content" => "S"},
        %{"role" => "user", "content" => "u1"},
        %{"role" => "tool", "content" => "t1"},
        %{"role" => "user", "content" => "u2"},
        # 40k de prompt de usuario: NO se trunca (solo los `tool` se truncan),
        # y 40k sigue por debajo del budget de 200k de un tool.
        %{"role" => "user", "content" => long}
      ]

      assert result == expected
    end

    test "el pipeline trunca solo el tool output que excede el budget" do
      long_tool = String.duplicate("c", 300)
      long_user = String.duplicate("u", 300)

      messages = [
        %{"role" => "user", "content" => long_user},
        %{"role" => "tool", "content" => long_tool}
      ]

      assert [
               %{"role" => "user", "content" => user_out},
               %{"role" => "tool", "content" => tool_out}
             ] =
               messages
               |> PromptOptimizer.stable_prefix()
               |> PromptOptimizer.lazy_cleanup(max_tool_content: 100)

      assert user_out == long_user
      assert tool_out =~ "[... 200 chars omitted ...]"
      assert String.length(tool_out) < 200
    end

    test "pipeline combinado sobre payload complejo: hoisting, dedup, trim, colapsado y truncado en una sola pasada" do
      long = String.duplicate("b", 40_050)

      vision_parts = [
        %{"type" => "text", "text" => "  describe la imagen  "},
        %{"type" => "image_url", "image_url" => %{"url" => "https://x/y.png"}}
      ]

      nested = %{"tool" => "fs.read", "output" => "raw\n\n\n\noutput  "}

      messages = [
        # System messages: uno duplicado con whitespace y otro genuinamente distinto.
        %{"role" => "user", "content" => "hola"},
        %{"role" => "system", "content" => "  regla  "},
        %{"role" => "system", "content" => "regla"},
        %{"role" => "system", "content" => "otra"},
        # tool messages consecutivos con mismo string content: dedup.
        %{"role" => "tool", "content" => "result A"},
        %{"role" => "tool", "content" => "result A"},
        %{"role" => "tool", "content" => "result A"},
        # tool message con content no-string (lista): pasa intacto y NO deduplica.
        %{"role" => "tool", "content" => vision_parts},
        %{"role" => "tool", "content" => vision_parts},
        # tool messages no consecutivos con mismo content: NO dedup.
        %{"role" => "tool", "content" => "X"},
        %{"role" => "assistant", "content" => "ok"},
        %{"role" => "tool", "content" => "X"},
        # String content con trim, colapsado de 3+ newlines y \n\n preservado.
        %{"role" => "user", "content" => "   texto\n\n\n\nlimpio   "},
        # Otro user con paragraph break doble preservado y single newline preservado.
        %{"role" => "user", "content" => "línea 1\nlínea 2\n\nlínea 3"},
        # Content nil: intacto.
        %{"role" => "user", "content" => nil},
        # Map content: intacto.
        %{"role" => "user", "content" => nested},
        # String content largo de un user: pasa intacto (solo `tool` se trunca).
        %{"role" => "user", "content" => long}
      ]

      result =
        messages
        |> PromptOptimizer.stable_prefix()
        |> PromptOptimizer.lazy_cleanup()

      expected = [
        # Systems hoisted al frente; "regla" y "  regla  " colapsan por trim.
        %{"role" => "system", "content" => "regla"},
        %{"role" => "system", "content" => "otra"},
        # No-system preservados en orden relativo.
        %{"role" => "user", "content" => "hola"},
        # 3 tool "result A" consecutivos → 1.
        %{"role" => "tool", "content" => "result A"},
        # tool con lista (no-string) pasa intacto; el duplicado consecutivo también pasa (no dedup de no-string).
        %{"role" => "tool", "content" => vision_parts},
        %{"role" => "tool", "content" => vision_parts},
        # "X" antes y después de "assistant" no se deduplican (no consecutivos).
        %{"role" => "tool", "content" => "X"},
        %{"role" => "assistant", "content" => "ok"},
        %{"role" => "tool", "content" => "X"},
        # Trim + colapsado de 3+ newlines → exactamente 2.
        %{"role" => "user", "content" => "texto\n\nlimpio"},
        # Single y double newline preservados.
        %{"role" => "user", "content" => "línea 1\nlínea 2\n\nlínea 3"},
        # nil intacto.
        %{"role" => "user", "content" => nil},
        # Map intacto.
        %{"role" => "user", "content" => nested},
        # User largo intacto: solo `tool` se trunca.
        %{"role" => "user", "content" => long}
      ]

      assert result == expected
    end
  end

  describe "strip_reasoning/1" do
    test "removes reasoning_content, thinking and reasoning from assistant messages only" do
      messages = [
        %{"role" => "system", "content" => "sys"},
        %{
          "role" => "assistant",
          "content" => "respuesta",
          "reasoning_content" => "pensamiento largo",
          "thinking" => %{"type" => "enabled"},
          "reasoning" => %{"effort" => "high"}
        },
        %{"role" => "user", "content" => "siguiente"}
      ]

      assert PromptOptimizer.strip_reasoning(messages) == [
               %{"role" => "system", "content" => "sys"},
               %{"role" => "assistant", "content" => "respuesta"},
               %{"role" => "user", "content" => "siguiente"}
             ]
    end

    test "non-assistant messages carrying the same keys are untouched" do
      messages = [
        %{"role" => "user", "content" => "x", "reasoning" => "keep me"}
      ]

      assert PromptOptimizer.strip_reasoning(messages) == messages
    end

    test "assistant messages without reasoning keys pass through equal" do
      messages = [%{"role" => "assistant", "content" => "plain"}]
      assert PromptOptimizer.strip_reasoning(messages) == messages
    end

    # Regression: a thinking-mode upstream serving `deepseek-v4.1-flash`
    # demands the tool-call turn's reasoning back and rejects the whole request
    # with 400 when it is gone:
    #   "The `reasoning_content` in the thinking mode must be passed back to
    #    the API."
    # Verified against the live upstream: the same body is 200 with the
    # field and 400 without it.
    test "keeps reasoning artifacts on an assistant turn that carries tool_calls" do
      tool_turn = %{
        "role" => "assistant",
        "content" => "",
        "reasoning_content" => "debo llamar la herramienta",
        "thinking" => %{"type" => "enabled"},
        "reasoning" => %{"effort" => "high"},
        "tool_calls" => [
          %{
            "id" => "call_00_1",
            "type" => "function",
            "function" => %{"name" => "terminal", "arguments" => "{}"}
          }
        ]
      }

      assert PromptOptimizer.strip_reasoning([tool_turn]) == [tool_turn]
    end

    test "keeps the tool-call turn's reasoning and still strips plain assistant turns" do
      tool_turn = %{
        "role" => "assistant",
        "content" => "",
        "reasoning_content" => "pienso antes de la herramienta",
        "tool_calls" => [
          %{
            "id" => "call_00_1",
            "type" => "function",
            "function" => %{"name" => "terminal", "arguments" => "{}"}
          }
        ]
      }

      messages = [
        %{"role" => "system", "content" => "sys"},
        %{"role" => "user", "content" => "corre el test"},
        tool_turn,
        %{"role" => "tool", "tool_call_id" => "call_00_1", "content" => "ok"},
        %{
          "role" => "assistant",
          "content" => "respuesta",
          "reasoning_content" => "esto ya es artefacto de salida"
        },
        %{"role" => "user", "content" => "gracias"}
      ]

      assert PromptOptimizer.strip_reasoning(messages) == [
               %{"role" => "system", "content" => "sys"},
               %{"role" => "user", "content" => "corre el test"},
               tool_turn,
               %{"role" => "tool", "tool_call_id" => "call_00_1", "content" => "ok"},
               %{"role" => "assistant", "content" => "respuesta"},
               %{"role" => "user", "content" => "gracias"}
             ]
    end

    test "an empty or non-list tool_calls value is not a tool-call turn" do
      messages = [
        %{
          "role" => "assistant",
          "content" => "x",
          "tool_calls" => [],
          "reasoning_content" => "y"
        },
        %{
          "role" => "assistant",
          "content" => "x",
          "tool_calls" => nil,
          "reasoning_content" => "y"
        },
        %{
          "role" => "assistant",
          "content" => "x",
          "tool_calls" => "nope",
          "reasoning_content" => "y"
        }
      ]

      assert PromptOptimizer.strip_reasoning(messages) == [
               %{"role" => "assistant", "content" => "x", "tool_calls" => []},
               %{"role" => "assistant", "content" => "x", "tool_calls" => nil},
               %{"role" => "assistant", "content" => "x", "tool_calls" => "nope"}
             ]
    end

    test "empty list and non-list inputs" do
      assert PromptOptimizer.strip_reasoning([]) == []
      assert PromptOptimizer.strip_reasoning(nil) == []
    end
  end

  ## SmartRouter use-case passes ###############################################

  describe "keep_last_n_images/2" do
    defp vision_message(text, url) do
      %{
        "role" => "user",
        "content" => [
          %{"type" => "text", "text" => text},
          %{"type" => "image_url", "image_url" => %{"url" => url}}
        ]
      }
    end

    test "keeps only the last n image-bearing messages" do
      messages = [
        vision_message("one", "data:one"),
        %{"role" => "assistant", "content" => "ok"},
        vision_message("two", "data:two"),
        vision_message("three", "data:three")
      ]

      optimized = PromptOptimizer.keep_last_n_images(messages, 2)
      encoded = Jason.encode!(optimized)

      refute encoded =~ "data:one"
      assert encoded =~ "data:two"
      assert encoded =~ "data:three"
      # The message itself survives with a deterministic placeholder.
      assert encoded =~ "[image omitted]"
    end

    test "nil and non-positive n are no-ops" do
      messages = [vision_message("one", "data:one")]

      assert PromptOptimizer.keep_last_n_images(messages, nil) == messages
      assert PromptOptimizer.keep_last_n_images(messages, 5) == messages
    end

    test "text-only conversations are untouched" do
      messages = [%{"role" => "user", "content" => "hola"}]
      assert PromptOptimizer.keep_last_n_images(messages, 0) == messages
    end
  end

  describe "window_history/2" do
    test "keeps the system block plus the last N turns" do
      messages = [
        %{"role" => "system", "content" => "SYS"},
        %{"role" => "user", "content" => "u1"},
        %{"role" => "assistant", "content" => "a1"},
        %{"role" => "user", "content" => "u2"},
        %{"role" => "assistant", "content" => "a2"},
        %{"role" => "user", "content" => "u3"}
      ]

      assert PromptOptimizer.window_history(messages, 2) == [
               %{"role" => "system", "content" => "SYS"},
               %{"role" => "user", "content" => "u2"},
               %{"role" => "assistant", "content" => "a2"},
               %{"role" => "user", "content" => "u3"}
             ]
    end

    test "never opens the window on an orphaned reply" do
      messages = [
        %{"role" => "user", "content" => "u1"},
        %{"role" => "assistant", "content" => "a1"},
        %{"role" => "user", "content" => "u2"},
        %{"role" => "assistant", "content" => "a2"}
      ]

      assert PromptOptimizer.window_history(messages, 1) == [
               %{"role" => "user", "content" => "u2"},
               %{"role" => "assistant", "content" => "a2"}
             ]
    end

    test "nil turns is a no-op" do
      messages = [%{"role" => "user", "content" => "u1"}]
      assert PromptOptimizer.window_history(messages, nil) == messages
    end
  end

  describe "compact_json_tools/1" do
    test "compacts tool_call arguments and tool outputs" do
      messages = [
        %{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [
            %{
              "id" => "call_1",
              "type" => "function",
              "function" => %{
                "name" => "read",
                "arguments" => ~s({"a": 1,   "b": null, "c": {"d": 2}})
              }
            }
          ]
        },
        %{"role" => "tool", "content" => ~s({"ok": true,  "why": null})}
      ]

      [call, tool] = PromptOptimizer.compact_json_tools(messages)

      assert call["tool_calls"] |> hd() |> get_in(["function", "arguments"]) ==
               ~s({"a":1,"c":{"d":2}})

      assert tool["content"] == ~s({"ok":true})
    end

    test "leaves non-JSON strings and unparseable content alone" do
      messages = [
        %{"role" => "tool", "content" => "plain text"},
        %{
          "role" => "assistant",
          "tool_calls" => [%{"function" => %{"arguments" => "{not json"}}]
        }
      ]

      assert PromptOptimizer.compact_json_tools(messages) == messages
    end
  end

  describe "stale_tool_trim/2" do
    defp tool_message(size, tag) do
      %{"role" => "tool", "content" => String.duplicate("#{tag} ", div(size, 3))}
    end

    test "trims old tool output when the saving crosses the threshold" do
      messages =
        [tool_message(4_000, "old")] ++
          Enum.map(1..6, fn i -> %{"role" => "user", "content" => "u#{i}"} end) ++
          [tool_message(400, "recent"), tool_message(400, "newest")]

      trimmed = PromptOptimizer.stale_tool_trim(messages, 10)

      assert hd(trimmed)["content"] =~ "omitted"
      # The last tool exchange always survives.
      assert Enum.at(trimmed, -1)["content"] == Enum.at(messages, -1)["content"]
      assert Enum.at(trimmed, -2)["content"] == Enum.at(messages, -2)["content"]
    end

    test "refuses to rewrite when the saving is below the threshold" do
      messages =
        [tool_message(400, "old")] ++
          Enum.map(1..6, fn i -> %{"role" => "user", "content" => "u#{i}"} end) ++
          [tool_message(400, "recent")]

      assert PromptOptimizer.stale_tool_trim(messages, 90) == messages
    end

    test "nil threshold is a no-op" do
      messages = [tool_message(4_000, "old")]
      assert PromptOptimizer.stale_tool_trim(messages, nil) == messages
    end
  end

  describe "pre-flight split and cheap apply_router_policy (P3)" do
    # The monolithic reference pipeline (what the proxy ran before P3): guard
    # rails injection first, then stable_prefix -> lazy_cleanup ->
    # strip_reasoning -> router policy.
    defp reference_preflight(messages, guard_rails, policy, pinned?) do
      messages =
        case guard_rails do
          rails when is_binary(rails) and rails != "" ->
            case messages do
              [%{"role" => "system", "content" => content} | rest] ->
                [%{"role" => "system", "content" => rails <> "\n\n" <> content} | rest]

              _ ->
                [%{"role" => "system", "content" => rails} | messages]
            end

          _ ->
            messages
        end

      payload =
        messages
        |> PromptOptimizer.stable_prefix()
        |> PromptOptimizer.lazy_cleanup()
        |> PromptOptimizer.strip_reasoning()

      {optimized, saved} =
        PromptOptimizer.apply_router_policy(%{"messages" => payload}, policy, pinned: pinned?)

      {optimized["messages"], saved}
    end

    test "preflight_base + preflight_messages equals the monolithic pipeline across routes" do
      messages = [
        %{"role" => "system", "content" => "  SYS\n\n\n\nbody  "},
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "mira"},
            %{"type" => "image_url", "image_url" => %{"url" => "data:one"}}
          ]
        },
        %{
          "role" => "assistant",
          "content" => "ok\n\n\n\nlisto",
          "reasoning_content" => "hidden"
        },
        %{"role" => "user", "content" => String.duplicate("u ", 20)},
        %{"role" => "assistant", "content" => String.duplicate("a ", 20)},
        %{"role" => "tool", "tool_call_id" => "c1", "content" => String.duplicate("t", 300)},
        %{"role" => "tool", "tool_call_id" => "c1", "content" => String.duplicate("t", 300)},
        %{"role" => "user", "content" => "final"}
      ]

      routes = [
        {"model-a", nil},
        {"model-b", "Guard B"},
        {"model-c", "Guard C\n\nwith spacing"}
      ]

      policies = [
        nil,
        %{
          keep_last_n_images: 1,
          max_history_turns: 2,
          compact_json: false,
          stale_tool_trim_threshold_pct: 10
        }
      ]

      for {_model, guard_rails} <- routes, policy <- policies, pinned? <- [false, true] do
        base = PromptOptimizer.preflight_base(messages)

        assert {new_messages, new_saved} =
                 PromptOptimizer.preflight_messages(base, guard_rails, policy, pinned: pinned?)

        assert {ref_messages, ref_saved} =
                 reference_preflight(messages, guard_rails, policy, pinned?)

        assert new_messages == ref_messages
        assert new_saved == ref_saved
      end
    end

    test "apply_router_policy returns {payload, nil} when no knob is active" do
      payload = %{"messages" => [%{"role" => "user", "content" => "hola"}]}

      policy = %{
        keep_last_n_images: nil,
        max_history_turns: nil,
        compact_json: false,
        stale_tool_trim_threshold_pct: nil
      }

      assert PromptOptimizer.apply_router_policy(payload, policy) == {payload, nil}
    end

    test "apply_router_policy returns 0 saved when an active knob changes nothing" do
      payload = %{"messages" => [%{"role" => "user", "content" => "hola"}]}

      assert {^payload, 0} =
               PromptOptimizer.apply_router_policy(payload, %{max_history_turns: 20})
    end
  end
end
