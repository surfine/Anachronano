import ghidra.app.script.GhidraScript;
import ghidra.app.decompiler.*;
import ghidra.program.model.listing.*;
import ghidra.program.model.address.*;
import ghidra.program.model.mem.*;
import ghidra.app.cmd.disassemble.ArmDisassembleCommand;
import java.io.*;
public class DecompAll2 extends GhidraScript {
  public void run() throws Exception {
    String out = getScriptArgs()[0];
    Memory mem = currentProgram.getMemory();
    for (MemoryBlock b : mem.getBlocks()) {
      if (!b.isExecute()) continue;
      for (Address a = b.getStart(); a.compareTo(b.getEnd()) < 0; a = a.add(2)) {
        int h = mem.getShort(a) & 0xffff;
        boolean push16 = (h & 0xff00) == 0xb500 || ((h & 0xfe00) == 0xb400 && (h & 0x100)!=0);
        boolean push32 = h == 0xe92d && (mem.getShort(a.add(2)) & 0x4000) != 0;
        if (!(push16 || push32)) continue;
        if (getFunctionContaining(a) != null) continue;
        if (getInstructionAt(a) == null) {
          ArmDisassembleCommand cmd = new ArmDisassembleCommand(a, null, true);
          cmd.applyTo(currentProgram, monitor);
        }
        createFunction(a, null);
      }
    }
    analyzeChanges(currentProgram);
    DecompInterface di = new DecompInterface();
    di.openProgram(currentProgram);
    PrintWriter pw = new PrintWriter(new FileWriter(out));
    for (Function f : currentProgram.getFunctionManager().getFunctions(true)) {
      DecompileResults r = di.decompileFunction(f, 60, monitor);
      pw.println("// ==== " + f.getName() + " @ " + f.getEntryPoint());
      if (r != null && r.getDecompiledFunction() != null) pw.println(r.getDecompiledFunction().getC());
      else pw.println("// failed");
    }
    pw.close();
  }
}
