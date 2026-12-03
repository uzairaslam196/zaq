defmodule ZaqWeb.Live.BO.AI.WorkflowStepEditor do
  @moduledoc """
  Presents a workflow node and its adjacent edges as editable fields.
  Converts submitted form rows into definition updates for the Engine.
  """
  use Phoenix.Component

  alias Zaq.Engine.Workflows.EdgeCondition
  alias ZaqWeb.Components.DesignSystem.Button, as: DSButton

  @pipelines ~w(process post_process)
  @batch_modules ~w(Zaq.Agent.Tools.Workflow.Batch Zaq.Agent.Tools.Workflow.Iterate)

  def new(definition, name) do
    nodes = definition["nodes"]
    edges = definition["edges"]

    case Enum.find_index(nodes, &(&1["name"] == name)) do
      nil ->
        nil

      node_index ->
        node = Enum.at(nodes, node_index)
        batch? = node["module"] in @batch_modules
        params = node["params"]
        config = if batch?, do: Map.drop(params, @pipelines), else: params

        adjacent =
          edges
          |> Enum.with_index()
          |> Enum.filter(fn {edge, _index} -> name in [edge["from"], edge["to"]] end)

        %{
          name: name,
          node: node,
          node_index: node_index,
          nodes: nodes,
          edges: edges,
          adjacent: adjacent,
          config: config,
          batch?: batch?,
          revision: definition["revision"],
          submitted: %{},
          error: nil
        }
    end
  end

  def valid_submission?(params) do
    valid_rows?(params["inputs"]) and
      valid_group?(params["children"], fn pipeline ->
        valid_group?(pipeline, &valid_rows?/1)
      end) and
      valid_group?(params["edges"], fn
        %{"mapping" => rows, "condition" => condition} when is_map(condition) ->
          valid_rows?(rows) and Enum.all?(condition, fn {_key, value} -> is_binary(value) end)

        _ ->
          false
      end)
  end

  defp valid_rows?(rows) when is_map(rows) do
    Enum.all?(rows, fn
      {_index, %{"key" => key, "value" => value}} -> is_binary(key) and is_binary(value)
      _ -> false
    end)
  end

  defp valid_rows?(_), do: false

  defp valid_group?(nil, _fun), do: true

  defp valid_group?(group, fun) when is_map(group) do
    Enum.all?(group, fn {_key, value} -> fun.(value) end)
  end

  defp valid_group?(_group, _fun), do: false

  def updates(editor, params) do
    with {:ok, config} <- parse_rows(params["inputs"], :json, "Step inputs"),
         {:ok, updated_params} <- merge_pipeline_inputs(editor, config, params["children"]),
         {:ok, edges} <- update_edges(editor, params["edges"] || %{}) do
      nodes =
        List.update_at(editor.nodes, editor.node_index, &Map.put(&1, "params", updated_params))

      {:ok, %{"nodes" => nodes, "edges" => edges}}
    end
  end

  defp merge_pipeline_inputs(%{batch?: false}, config, _children), do: {:ok, config}

  defp merge_pipeline_inputs(editor, config, children) do
    with false <- Enum.any?(@pipelines, &Map.has_key?(config, &1)),
         {:ok, pipelines} <- update_pipelines(editor.node["params"], children || %{}) do
      {:ok, Map.merge(config, Map.new(pipelines))}
    else
      true -> {:error, "Edit batch steps in their own input sections."}
      {:error, _} = error -> error
    end
  end

  defp update_pipelines(params, fields) do
    params
    |> Map.take(@pipelines)
    |> collect(fn {key, nodes} ->
      with {:ok, updated} <- update_children(nodes, fields[key] || %{}) do
        {:ok, {key, updated}}
      end
    end)
  end

  defp update_children(nodes, fields) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> collect(fn {node, index} ->
      case parse_rows(fields[to_string(index)], :json, node["name"]) do
        {:ok, params} -> {:ok, Map.put(node, "params", params)}
        error -> error
      end
    end)
  end

  defp update_children(value, _fields), do: {:ok, value}

  defp update_edges(editor, fields) do
    adjacent = Map.new(editor.adjacent, fn {edge, index} -> {index, edge} end)

    editor.edges
    |> Enum.with_index()
    |> collect(fn {edge, index} ->
      if Map.has_key?(adjacent, index) do
        update_edge(edge, fields[to_string(index)] || %{})
      else
        {:ok, edge}
      end
    end)
  end

  defp update_edge(edge, fields) do
    label = "#{edge["from"]} → #{edge["to"]}"

    with {:ok, mapping} <- parse_rows(fields["mapping"], :text, "#{label} mapping"),
         {:ok, condition} <- parse_condition(fields["condition"] || %{}, label) do
      edge = Map.put(edge, "mapping", mapping)

      {:ok,
       if(condition,
         do: Map.put(edge, "condition", condition),
         else: Map.delete(edge, "condition")
       )}
    end
  end

  defp parse_condition(%{"op" => op} = fields, label) when op != "" do
    condition = Map.take(fields, ["field", "op"])

    condition =
      if fields["type"] in [nil, ""],
        do: condition,
        else: Map.put(condition, "type", fields["type"])

    case fields["value"] do
      value when value in [nil, ""] ->
        {:ok, condition}

      value ->
        case Jason.decode(value) do
          {:ok, decoded} -> {:ok, Map.put(condition, "value", decoded)}
          {:error, _} -> {:error, "#{label}: condition value must be valid JSON."}
        end
    end
  end

  defp parse_condition(_fields, _label), do: {:ok, nil}

  defp parse_rows(rows, mode, label) when is_map(rows) do
    rows
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn
      {_, %{"remove" => "true"}}, acc ->
        {:cont, acc}

      {_, %{"key" => "", "value" => ""}}, acc ->
        {:cont, acc}

      {_, %{"key" => key, "value" => value}}, {:ok, acc}
      when is_binary(key) and is_binary(value) ->
        case parse_row(acc, key, value, mode, label) do
          {:ok, _} = result -> {:cont, result}
          error -> {:halt, error}
        end

      _, _ ->
        {:halt, {:error, "#{label}: invalid input row."}}
    end)
  end

  defp parse_rows(_rows, _mode, label), do: {:error, "#{label}: missing input rows."}

  defp parse_row(acc, key, value, mode, label) do
    cond do
      String.trim(key) == "" ->
        {:error, "#{label}: enter a key for each value."}

      Map.has_key?(acc, key) ->
        {:error, "#{label}: #{key} is listed more than once."}

      mode == :text ->
        {:ok, Map.put(acc, key, value)}

      true ->
        case Jason.decode(value) do
          {:ok, decoded} -> {:ok, Map.put(acc, key, decoded)}
          {:error, _} -> {:error, "#{label}: #{key} must be a valid JSON value."}
        end
    end
  end

  defp collect(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  def validation_message(fields), do: Enum.join(errors(fields, []), " ")

  defp errors(fields, path) when is_map(fields) do
    Enum.flat_map(fields, fn {name, value} -> errors(value, path ++ [to_string(name)]) end)
  end

  defp errors(items, path) when is_list(items) do
    items
    |> Enum.with_index(1)
    |> Enum.flat_map(fn
      {message, _index} when is_binary(message) -> ["#{Enum.join(path, " ")}: #{message}."]
      {value, index} -> errors(value, path ++ [to_string(index)])
    end)
  end

  attr :editor, :map, required: true
  attr :editable, :boolean, required: true

  def panel(assigns) do
    assigns = assign(assigns, :pipelines, @pipelines)

    ~H"""
    <aside id="workflow-step-editor" class="w-full flex-1 min-w-0 space-y-3">
      <h2 class="text-sm font-semibold">{@editor.name}</h2>
      <form id="workflow-step-form" phx-submit="save_step_edit" class="space-y-3">
        <p :if={@editor.error} role="alert" class="rounded border border-red-400 p-3 text-sm">
          {@editor.error}
        </p>
        <fieldset disabled={not @editable} class="space-y-3">
          <section class="rounded-xl border p-4 space-y-2">
            <h3 class="text-sm font-semibold">
              {if @editor.batch?, do: "Batch configuration", else: "Step inputs"}
            </h3>
            <p :if={@editable} class="text-xs">Enter values as JSON. Put text in double quotes.</p>
            <.rows
              prefix="inputs"
              values={@editor.config}
              mode={:json}
              submitted={@editor.submitted["inputs"]}
              editable={@editable}
            />
          </section>
          <section
            :for={
              pipeline <-
                Enum.filter(
                  @pipelines,
                  &(@editor.batch? && is_list(@editor.node["params"][&1]) &&
                      @editor.node["params"][&1] != [])
                )
            }
            class="rounded-xl border p-4 space-y-3"
          >
            <h3 class="text-sm font-semibold">
              {if pipeline == "process", do: "Batch steps", else: "Post-processing steps"}
            </h3>
            <details :for={{node, index} <- Enum.with_index(@editor.node["params"][pipeline])} open>
              <summary class="text-sm font-medium">{node["name"]}</summary>
              <.rows
                prefix={"children[#{pipeline}][#{index}]"}
                values={node["params"] || %{}}
                mode={:json}
                submitted={get_in(@editor.submitted, ["children", pipeline, to_string(index)])}
                editable={@editable}
              />
            </details>
          </section>
          <section :for={direction <- [:incoming, :outgoing]} class="rounded-xl border p-4 space-y-3">
            <h3 class="text-sm font-semibold">
              {if direction == :incoming, do: "Incoming edges", else: "Outgoing edges"}
            </h3>
            <% edges =
              Enum.filter(@editor.adjacent, fn {edge, _} ->
                if direction == :incoming,
                  do: edge["to"] == @editor.name,
                  else: edge["from"] == @editor.name
              end) %>
            <p :if={edges == []} class="text-sm">None</p>
            <details :for={{edge, index} <- edges} open class="space-y-2">
              <summary class="text-sm font-medium">{edge["from"]} → {edge["to"]}</summary>
              <h4 class="text-xs font-semibold">Mapping</h4>
              <.rows
                prefix={"edges[#{index}][mapping]"}
                values={edge["mapping"] || %{}}
                mode={:text}
                submitted={get_in(@editor.submitted, ["edges", to_string(index), "mapping"])}
                editable={@editable}
              />
              <.condition
                prefix={"edges[#{index}][condition]"}
                data={edge["condition"] || %{}}
                submitted={get_in(@editor.submitted, ["edges", to_string(index), "condition"])}
              />
            </details>
          </section>
        </fieldset>
        <div class="flex justify-end gap-2">
          <DSButton.button type="button" variant={:secondary} phx-click="cancel_step_edit">
            {if @editable, do: "Cancel", else: "Close"}
          </DSButton.button>
          <DSButton.button :if={@editable} type="submit" variant={:primary}>Save step</DSButton.button>
        </div>
      </form>
    </aside>
    """
  end

  defp rows(assigns) do
    rows =
      if is_map(assigns.submitted) do
        Enum.sort(assigns.submitted)
      else
        fields =
          assigns.values
          |> Enum.sort()
          |> Enum.map(fn {key, value} ->
            %{
              "key" => key,
              "value" => if(assigns.mode == :json, do: Jason.encode!(value), else: value)
            }
          end)

        fields = if assigns.editable, do: fields ++ [%{"key" => "", "value" => ""}], else: fields
        Enum.with_index(fields, fn field, index -> {to_string(index), field} end)
      end

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <p :if={@rows == []} class="text-sm">None</p>
    <div :for={{index, row} <- @rows} class="grid grid-cols-2 gap-2 py-1">
      <label class="text-xs">
        {if @mode == :text, do: "Target input", else: "Parameter"}
        <input class={field_class()} name={"#{@prefix}[#{index}][key]"} value={row["key"]} />
      </label>
      <label class="text-xs">
        {if @mode == :text, do: "Source path", else: "Value"}
        <input class={field_class()} name={"#{@prefix}[#{index}][value]"} value={row["value"]} />
      </label>
      <label :if={@editable and row["key"] != ""} class="text-xs">
        <input
          type="checkbox"
          name={"#{@prefix}[#{index}][remove]"}
          value="true"
          checked={row["remove"] == "true"}
        /> Remove
      </label>
    </div>
    """
  end

  defp condition(assigns) do
    data =
      assigns.submitted ||
        Map.put(
          assigns.data,
          "value",
          if(Map.has_key?(assigns.data, "value"),
            do: Jason.encode!(assigns.data["value"]),
            else: ""
          )
        )

    assigns = assign(assigns, data: data, ops: Enum.map(EdgeCondition.ops(), &to_string/1))

    ~H"""
    <div class="grid grid-cols-2 gap-2">
      <label class="text-xs">
        Condition
        <select class={field_class()} name={"#{@prefix}[op]"}>
          <option value="">Always</option>
          <option :for={op <- @ops} value={op} selected={op == @data["op"]}>{op}</option>
        </select>
      </label>
      <label class="text-xs">
        Field <input class={field_class()} name={"#{@prefix}[field]"} value={@data["field"]} />
      </label>
      <label class="text-xs">
        Comparison type
        <select class={field_class()} name={"#{@prefix}[type]"}>
          <option value="">Default</option>
          <option :for={type <- ~w(date datetime)} value={type} selected={type == @data["type"]}>
            {type}
          </option>
        </select>
      </label>
      <label class="text-xs">
        Expected value (JSON)
        <input class={field_class()} name={"#{@prefix}[value]"} value={@data["value"]} />
      </label>
    </div>
    """
  end

  defp field_class do
    "mt-1 block w-full rounded border px-2 py-1 text-sm bg-[var(--zaq-surface-color-raised)] text-[var(--zaq-text-color-body-default)]"
  end
end
