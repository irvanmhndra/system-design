# Demo data: bin/rails db:seed. Safe to run twice.
return if Organization.exists?(name: "Acme")

acme = Organization.create!(name: "Acme")
ana = acme.users.create!(handle: "ana", name: "Ana Wijaya")
budi = acme.users.create!(handle: "budi", name: "Budi Santoso")
citra = acme.users.create!(handle: "citra", name: "Citra Dewi")
dewi = acme.users.create!(handle: "dewi", name: "Dewi Lestari") # read-only

eng = Projects::Create.call(creator: ana, key: "ENG", name: "Engineering")
eng.project_members.create!(user: budi, role: "member")
eng.project_members.create!(user: citra, role: "member")
eng.project_members.create!(user: dewi, role: "viewer")

create = ->(**attrs) { Issues::Create.call(project: eng, actor: ana, **attrs) }
epic = create.(title: "Checkout revamp", issue_type: "epic", description: "Make checkout faster and easier to change")
login = create.(title: "Fix login timeout on mobile", issue_type: "bug", priority: "highest", assignee: "budi", story_points: 3, description: "Sessions expire after 5 minutes on slow networks")
cart = create.(title: "Persist the cart across devices", issue_type: "story", parent: epic.key, assignee: "citra", story_points: 5)
address = create.(title: "Address autocomplete", issue_type: "story", parent: epic.key, assignee: "budi", story_points: 8)
pay = create.(title: "Add QRIS as a payment method", issue_type: "story", parent: epic.key, priority: "high", story_points: 8)
create.(title: "Upgrade Rails to the next minor", priority: "low", story_points: 2)
create.(title: "Write the on-call runbook", story_points: 3)
create.(title: "Remove the old search endpoint", priority: "lowest", story_points: 1)

sprint = eng.sprints.create!(name: "Sprint 1", goal: "Fix login and start on checkout")
Sprints::AssignIssues.call(project: eng, actor: ana, sprint:, keys: [ login, cart, address, pay ].map(&:key))
Sprints::Start.call(sprint)
eng.sprints.create!(name: "Sprint 2", goal: "Finish checkout")

move = ->(issue, *statuses) { statuses.each { |to| Issues::Transition.call(issue: issue.reload, actor: ana, to:) } }
move.(login, "In Progress", "In Review", "Done")
move.(cart, "In Progress", "In Review")
move.(address, "In Progress")
Issues::AddComment.call(issue: cart.reload, author: ana, body: "@budi can you review the merge strategy for guest carts?")

# A second tenant, to try isolation: Eko can't see ENG, and Ana can't see SEC.
globex = Organization.create!(name: "Globex")
eko = globex.users.create!(handle: "eko", name: "Eko Prasetyo")
sec = Projects::Create.call(creator: eko, key: "SEC", name: "Globex Security")
Issues::Create.call(project: sec, actor: eko, title: "Rotate production database credentials", priority: "highest")

puts "Seeded. Try: bin/rails 'demo:token[ana]'"
