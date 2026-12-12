///|
priv struct BenchPreflight {
  stability : @scpi.Stability?
  samples : Array[Double]
  roles : Int32
  mut arrived : Int32
  mut accepted : Bool
  ready : @cond_var.Cond
}

///|
fn BenchPreflight::arrive(self : BenchPreflight, accepted : Bool) -> Unit {
  self.accepted = self.accepted && accepted
  self.arrived += 1
  if self.arrived == self.roles || !self.accepted {
    self.ready.broadcast()
  }
}

///|
fn BenchPreflight::reject(self : BenchPreflight) -> Unit {
  self.accepted = false
  self.ready.broadcast()
}

///|
async fn BenchPreflight::wait(self : BenchPreflight) -> Bool {
  while self.accepted && self.arrived < self.roles {
    self.ready.wait()
  }
  self.accepted
}

///|
/// Keep the verified sockets open across the joint preflight, then capture in parallel.
pub async fn capture_bench(
  plan : @scpi.BenchPlan,
  bindings : Array[@scpi.Board],
  samples~ : Array[Double] = [],
  timeout_ms~ : Int32 = 3000,
) -> Array[@scpi.BenchCapture] {
  guard bindings.length() == plan.roles.length() && bindings.length() > 0 else {
    raise @scpi.PlanError("bench binding count does not match the plan")
  }
  let seen = Map([])
  for index, binding in bindings {
    validate_endpoint(binding.host, binding.port, timeout_ms)
    let endpoint = binding.endpoint.key()
    guard binding.id == plan.roles[index].name && !seen.contains(endpoint) else {
      raise @scpi.PlanError("bench bindings must be distinct and in role order")
    }
    seen[endpoint] = true
  }
  let preflight = {
    stability: plan.stability,
    samples,
    roles: bindings.length(),
    arrived: 0,
    accepted: true,
    ready: @cond_var.Cond(),
  }
  let origin = @aio.now()
  let tasks : Array[async () -> @scpi.BenchCapture] = []
  for index, binding in bindings {
    let role = plan.roles[index]
    tasks.push(async fn() {
      let (trace, window) = capture_on_socket(
        role.plan,
        binding.host,
        _ => (),
        binding.port,
        timeout_ms,
        Some(preflight),
        origin,
        validate_role=role.name,
        endpoint=binding.endpoint,
      )
      { role: role.name, trace, window, }
    })
  }
  @aio.all(tasks[:])
}
