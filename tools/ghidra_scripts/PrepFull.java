// Pre-script for the one-time full analysis (12-26, owner: "go ahead with ... the other two"): the analyzers that cost the most
// time on a 350 MB exe and give us nothing for "who calls what" are switched off; everything that finds functions and references
// stays on (the .pdata exception table gives the function starts, the reference analyzers give the call graph).
import ghidra.app.script.GhidraScript;
import java.util.Map;

public class PrepFull extends GhidraScript {
    @Override
    public void run() throws Exception {
        String[] off = {
            "Decompiler Switch Analysis", "Decompiler Parameter ID", "Stack", "Embedded Media", "DWARF", "PDB Universal", "PDB MSDIA",
            "Aggressive Instruction Finder", "Condense Filler Bytes", "Variadic Function Signature Override", "Call-Fixup Installer",
            "Function ID", "Library Identification", "Apply Data Archives", "Create Address Tables - One Time", "Scalar Operand References"
        };
        Map<String, String> opts = getCurrentAnalysisOptionsAndValues(currentProgram);
        for (String o : off) {
            if (opts.containsKey(o)) { setAnalysisOption(currentProgram, o, "false"); println("analyzer off: " + o); }
        }
        for (String k : opts.keySet()) if (!k.contains(".")) println("analyzer: " + k + " = " + getCurrentAnalysisOptionsAndValues(currentProgram).get(k));
    }
}
