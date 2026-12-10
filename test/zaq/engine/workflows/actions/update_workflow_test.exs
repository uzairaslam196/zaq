defmodule Zaq.Engine.Workflows.Actions.UpdateWorkflowTest do
  use Zaq.DataCase, async: true

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Actions.UpdateWorkflow
  alias Zaq.Engine.Workflows.Workflow

  setup do
    Mox.stub(Zaq.NodeRouterMock, :dispatch, & &1)

    nodes =
      for {name, index} <- Enum.with_index(["source", "target"]) do
        %{
          "name" => name,
          "index" => index,
          "type" => "action",
          "module" => "Zaq.Agent.Tools.Workflow.Concat",
          "params" => %{"parts" => [name]}
        }
      end

    edge = %{"from" => "source", "to" => "target", "mapping" => %{"value" => "source.result"}}

    {:ok, workflow} =
      Workflows.create_workflow(%{
        "name" => "Original",
        "description" => "Keep this",
        "status" => "active",
        "nodes" => nodes,
        "edges" => [edge]
      })

    %{workflow: workflow, edge: edge}
  end

  test "saves mapping changes without altering existing run snapshots", %{
    workflow: workflow,
    edge: edge
  } do
    {:ok, existing_run} = Workflows.create_run(workflow, manual_event())
    changed_edge = put_in(edge, ["mapping", "value"], "result")

    assert {:ok, %{workflow: updated}} = execute_update(workflow, %{"edges" => [changed_edge]})
    assert updated["id"] == workflow.id
    assert updated["description"] == "Keep this"
    assert updated["status"] == workflow.status
    assert updated["nodes"] == Workflows.workflow_definition(workflow)["nodes"]
    assert updated["edges"] == [changed_edge]

    assert Workflows.get_run(existing_run.id).steps_snapshot["edges"] == [edge]

    {:ok, next_run} =
      workflow.id |> Workflows.get_workflow!() |> Workflows.create_run(manual_event())

    assert next_run.steps_snapshot["edges"] == [changed_edge]
  end

  test "rejects stale definitions and preserves the first change", %{workflow: workflow} do
    assert {:ok, _} = execute_update(workflow, %{"name" => "First"})

    assert {:error, %{details: %{code: :conflict}}} =
             execute_update(workflow, %{"name" => "Stale"})

    assert Workflows.get_workflow!(workflow.id).name == "First"
  end

  test "distinguishes invalid parameters, mappings, graphs, and a missing workflow", %{
    workflow: workflow,
    edge: edge
  } do
    assert {:error, %{details: %{code: :validation, fields: %{updates: _}}}} =
             execute_update(workflow, %{"status" => "archived"})

    assert {:error, %{details: %{code: :validation, fields: %{edges: _}}}} =
             execute_update(workflow, %{"edges" => [Map.put(edge, "mapping", %{"value" => 123})]})

    assert {:error, %{details: %{code: :validation, fields: %{nodes: _}}}} =
             execute_update(workflow, %{"edges" => [Map.put(edge, "to", "missing")]})

    assert {:error, %{details: %{code: :not_found}}} =
             execute_update(%{workflow | id: Ecto.UUID.generate()}, %{"name" => "Missing"})
  end

  test "rejects a no-op Start edge without persisting the update", %{
    workflow: workflow,
    edge: edge
  } do
    edges = [%{"from" => "start", "to" => "source"}, edge]

    assert {:error, %{details: %{code: :validation, fields: %{edges: messages}}}} =
             execute_update(workflow, %{"edges" => edges})

    assert ~s(Start edge to "source" must have a mapping or condition) in messages
    assert Workflows.workflow_definition(Workflows.get_workflow!(workflow.id))["edges"] == [edge]
  end

  test "updates from the agent registry through the selected Action", %{workflow: workflow} do
    assert {:ok, [UpdateWorkflow]} = Zaq.Agent.Tools.Registry.resolve_modules(["workflow.update"])

    assert {:ok, %{workflow: %{"name" => "From agent"}}} =
             Jido.Exec.run(UpdateWorkflow, %{
               workflow_id: workflow.id,
               expected_revision: Workflow.revision(workflow),
               updates: %{"name" => "From agent"}
             })
  end

  test "a workflow step can execute the same Action", %{workflow: target} do
    {:ok, caller} =
      Workflows.create_workflow(%{
        "name" => "Update definition",
        "status" => "active",
        "nodes" => [
          %{
            "name" => "update",
            "index" => 0,
            "type" => "action",
            "module" => "Zaq.Engine.Workflows.Actions.UpdateWorkflow",
            "params" => %{
              "workflow_id" => target.id,
              "expected_revision" => Workflow.revision(target),
              "updates" => %{"name" => "From workflow"}
            }
          }
        ]
      })

    assert {:ok, %{status: "completed"}} = Workflows.create_and_start_run(caller, manual_event())
    assert Workflows.get_workflow!(target.id).name == "From workflow"
  end

  defp manual_event do
    %{
      Zaq.Event.new(%{}, :engine)
      | assigns: %{trigger_type: :manual, input: %{}, skip_permissions: true}
    }
  end

  defp execute_update(workflow, updates) do
    Jido.Exec.run(UpdateWorkflow, %{
      workflow_id: workflow.id,
      expected_revision: Workflow.revision(workflow),
      updates: updates
    })
  end
end
