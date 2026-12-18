# frozen_string_literal: true

# Declared Graph: a plan is only as good as the order it promises. Since
# agentic 0.3.0 the plan document itself carries the graph - each task
# may name an `id`, the ids it runs after (`depends_on`), the upstream
# outputs it reads by name (`needs`), and whether its own failure
# should stop its dependents (`on_failure`). ExecutionPlan#validate!
# refuses dangling ids and cycles before anything runs; the
# orchestrator then honors the edges.
#
# The scenario is a Monday ops digest. The vendor status page is
# flaky, so its task says `on_failure: continue`: the digest still
# ships, and says plainly that vendor status is unknown. Billing has
# no such tolerance, so the invoice run behind it is skipped.
#
# TaskPlanner writes this JSON when an LLM plans the goal; here the
# plan is written by hand, and each task's work is a lambda at the
# seam where its agent would sit.
#
#   bundle exec ruby examples/declared_graph.rb
#
# Runs offline; exits 1 unless bad graphs are refused, the digest
# runs after its inputs and branches on the vendor failure, and the
# invoices are skipped.

require "bundler/setup"
require "agentic"
require "json"

Agentic.logger.level = :fatal

def agent(name) = {"name" => name, "description" => "lambda stand-in", "instructions" => "w"}

PLAN_JSON = JSON.generate(
  "tasks" => [
    {"id" => "incidents", "description" => "Count last week's incidents", "agent" => agent("pager")},
    {"id" => "deploys", "description" => "Count last week's deploys", "agent" => agent("ci")},
    {"id" => "vendor", "description" => "Read the vendor status page", "agent" => agent("scraper"),
     "on_failure" => "continue"},
    {"id" => "billing", "description" => "Close the billing period", "agent" => agent("ledger")},
    {"id" => "invoices", "description" => "Send invoices", "agent" => agent("mailer"), "depends_on" => ["billing"]},
    {"id" => "digest", "description" => "Write the Monday digest", "agent" => agent("writer"),
     "needs" => {"incidents" => "incidents", "deploys" => "deploys", "vendor" => "vendor"}}
  ],
  "expected_answer" => {"format" => "text", "sections" => ["digest"], "length" => "short"}
)

# 1. Refuse what can't run. Two broken copies of the same plan.
def refusal(tasks)
  Agentic::ExecutionPlan.from_hash("tasks" => tasks, "expected_answer" => nil.to_h).validate!
  nil
rescue Agentic::ExecutionPlan::InvalidPlanError => e
  e.message
end
good = JSON.parse(PLAN_JSON)["tasks"]
dangling = refusal(good.map { |t| (t["id"] == "invoices") ? t.merge("depends_on" => ["biling"]) : t })
cyclic = refusal(good.map { |t| (t["id"] == "billing") ? t.merge("depends_on" => ["invoices"]) : t })

# 2. Load the good plan and hand its edges to the orchestrator - the
# same few lines the CLI runs for `agentic execute --plan`.
plan = Agentic::ExecutionPlan.from_hash(JSON.parse(PLAN_JSON)).validate!
work = {
  "incidents" => ->(_t) { 3 },
  "deploys" => ->(_t) { 41 },
  "vendor" => ->(_t) { raise IOError, "status page timed out" },
  "billing" => ->(_t) { raise ArgumentError, "period already closed" },
  "invoices" => ->(_t) { :sent },
  "digest" => ->(t) {
    vendor = t.needs.succeeded?(:vendor) ? t.needs.vendor : "unknown (#{t.needs.failure_of(:vendor).message})"
    "#{t.needs.incidents} incidents, #{t.needs.deploys} deploys, vendor: #{vendor}"
  }
}
order = []
orchestrator = Agentic::PlanOrchestrator.new(concurrency_limit: 2,
  retry_policy: {max_retries: 0, retryable_errors: []},
  lifecycle_hooks: {before_task_execution: ->(task_id:, task:) { order << task.description }})
by_id = plan.tasks.to_h { |d| [d.id, Agentic::Task.new(description: d.description, agent_spec: d.agent)] }
plan.tasks.each do |d|
  orchestrator.add_task(by_id[d.id], d.depends_on.map { |id| by_id[id] },
    agent: work[d.id], on_failure: d.on_failure.to_sym,
    needs: d.needs.empty? ? nil : d.needs.to_h { |name, id| [name.to_sym, by_id[id]] })
end
result = orchestrator.execute_plan
status = ->(id) { result.results[by_id[id].id] }

puts "DECLARED GRAPH (a Monday ops digest)"
puts
puts "  refused before running:"
puts "    #{dangling}"
puts "    #{cyclic}"
puts
puts "  ran, in order: #{order.join(" -> ")}"
puts "  digest: #{status.call("digest").output}"
puts "  invoices: #{status.call("invoices").skipped? ? "skipped (billing failed, and billing does not continue)" : "RAN"}"
puts "  plan: #{result.status}; round-trip: #{(plan.to_h.to_json == Agentic::ExecutionPlan.from_hash(JSON.parse(plan.to_h.to_json)).to_h.to_json) ? "lossless" : "LOSSY"}"
puts

failures = []
failures << "dangling id not refused" unless dangling.to_s.include?("biling")
failures << "cycle not refused" unless cyclic.to_s.include?("cycle")
inputs = ["Count last week's incidents", "Count last week's deploys", "Read the vendor status page"]
failures << "digest ran before its inputs" unless inputs.all? { |d| order.index(d) < order.index("Write the Monday digest") }
failures << "digest lost the vendor failure" unless status.call("digest").output.to_s.include?("unknown (status page timed out)")
failures << "invoices should be skipped" unless status.call("invoices").skipped?
failures << "plan should be a partial failure" unless result.status == :partial_failure

puts "  what the document now promises: the digest waits for all three"
puts "  inputs and reads them BY NAME, not by position; a flaky source"
puts "  marked continue becomes a sentence in the digest instead of a"
puts "  missing digest; a hard dependency still stops what is behind it;"
puts "  and a typo or a loop in the plan is a refusal with a name in it,"
puts "  before a single agent is paid. the plan status stays"
puts "  partial_failure - continuing is tolerance, not forgiveness."
puts "  failures: #{failures.empty? ? "none" : failures.join("; ")}"
exit(failures.empty? ? 0 : 1)
