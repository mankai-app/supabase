const { execFileSync } = require("node:child_process");
const { existsSync, readFileSync, writeFileSync } = require("node:fs");

const [mode, ...filenames] = process.argv.slice(2);
if (mode !== "--write" && mode !== "--check") {
  console.error(
    "Usage: node scripts/format-sql.cjs <--write|--check> [files...]",
  );
  process.exit(1);
}

const isIgnored = (file) =>
  /(?:^|[\\/])supabase[\\/]migrations[\\/]/.test(file);

const files = (
  filenames.length
    ? filenames
    : execFileSync(
        "git",
        ["ls-files", "--cached", "--others", "--exclude-standard", "-z"],
        {
          encoding: "utf8",
        },
      )
        .split("\0")
        .filter((file) => file.endsWith(".sql") && existsSync(file))
).filter((file) => !isIgnored(file));

const options = ["--no-rcfile", "--spaces", "2", "--keyword-case", "1"];

for (const file of [...new Set(files)].sort()) {
  const original = readFileSync(file, "utf8");
  let formatted;
  try {
    formatted = execFileSync("pg_format", options, {
      input: original,
      encoding: "utf8",
    }).replace(/\n+$/, "\n");
  } catch (error) {
    console.error(
      error.code === "ENOENT"
        ? "pg_format is required. Install pgFormatter (brew install pgformatter on macOS)."
        : "Failed to format: " + file,
    );
    process.exit(1);
  }

  if (original === formatted) continue;

  if (mode === "--check") {
    console.error("Needs formatting: " + file);
    process.exitCode = 1;
  } else {
    writeFileSync(file, formatted);
    console.log("Formatted: " + file);
  }
}

if (mode === "--check") {
  if (process.exitCode) {
    console.error("Run yarn format to format SQL files.");
  } else {
    console.log("SQL formatting is up to date.");
  }
}
