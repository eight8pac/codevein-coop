// Post-script for the full analysis: every function (entry, size, name) and every call/jump reference into a function, as two
// tab-separated files that tools/callgraph.py reads (instant "who calls X" / "what does X call" without starting Ghidra).
// Args: <output folder>
import ghidra.app.script.GhidraScript;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.FunctionIterator;
import ghidra.program.model.symbol.Reference;
import ghidra.program.model.symbol.ReferenceIterator;
import ghidra.program.model.symbol.RefType;
import java.io.BufferedWriter;
import java.io.FileWriter;

public class ExportCalls extends GhidraScript {
    @Override
    public void run() throws Exception {
        String dir = getScriptArgs()[0];
        BufferedWriter fn = new BufferedWriter(new FileWriter(dir + "\\functions.tsv"), 1 << 20);
        BufferedWriter cl = new BufferedWriter(new FileWriter(dir + "\\calls.tsv"), 1 << 20);
        fn.write("entry\tsize\tname\n");
        cl.write("from_site\tfrom_func\tto_func\tkind\n");
        FunctionIterator it = currentProgram.getFunctionManager().getFunctions(true);
        long nf = 0, nc = 0;
        while (it.hasNext() && !monitor.isCancelled()) {
            Function f = it.next();
            fn.write(f.getEntryPoint() + "\t" + f.getBody().getNumAddresses() + "\t" + f.getName() + "\n");
            nf++;
            ReferenceIterator refs = currentProgram.getReferenceManager().getReferencesTo(f.getEntryPoint());
            while (refs.hasNext()) {
                Reference r = refs.next();
                RefType t = r.getReferenceType();
                String kind = t.isCall() ? "call" : t.isJump() ? "jump" : t.isData() ? "data" : t.toString();
                Function from = getFunctionContaining(r.getFromAddress());
                cl.write(r.getFromAddress() + "\t" + (from == null ? "-" : from.getEntryPoint().toString()) + "\t" + f.getEntryPoint() + "\t" + kind + "\n");
                nc++;
            }
        }
        fn.close(); cl.close();
        println("ExportCalls: " + nf + " functions, " + nc + " references -> " + dir);
    }
}
