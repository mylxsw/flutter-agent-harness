export default function (pi: any) {
  pi.on("tool_call", async (event: any, ctx: any) => {
    if (event.toolName === "bash") {
      if (event.input.command === "dart test/fixtures/phase3/check.dart") return;
      return {block:true, reason:"Only the exact requested Dart check command is allowed."};
    }
    if (!["edit", "write"].includes(event.toolName)) return;
    const input = event.input;
    const path = String(input.path).replace(/^\.\//, "");
    if (!["test/fixtures/phase3/calc.dart", "test/fixtures/phase3/check.dart"].includes(path))
      return {block:true, reason:"Only the two fixture files are in scope."};
    const changes = input.edits?.map((e: any) => "- " + e.oldText + "\n+ " + e.newText).join("\n") ?? input.content;
    const action = await ctx.ui.select("Benchmark edit approval: " + path + "\n" + changes,
      ["Allow once", "Deny with reason"]);
    if (action === "Allow once") return;
    const reason = action === "Deny with reason" ? await ctx.ui.input("Rejection reason") : undefined;
    return {block:true, reason: reason || "Edit denied."};
  });
}
