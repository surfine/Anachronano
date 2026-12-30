import ghidra.app.script.GhidraScript;
import ghidra.app.decompiler.*;
import ghidra.program.model.listing.*;
import ghidra.program.model.address.*;
import ghidra.program.model.mem.*;
import ghidra.program.model.lang.*;
import ghidra.app.cmd.disassemble.ArmDisassembleCommand;
import java.io.*;
import java.math.BigInteger;
public class DecompRange extends GhidraScript {
  public void run() throws Exception {
    String[] a = getScriptArgs();
    String out = a[0];
    long lo = Long.decode(a[1]), hi = Long.decode(a[2]);
    Memory mem = currentProgram.getMemory();
    Register tm = currentProgram.getRegister("TMode");
    AddressSpace sp = currentProgram.getAddressFactory().getDefaultAddressSpace();
    for (long x = lo; x < hi; x += 2) {
      Address ad = sp.getAddress(x);
      int h = mem.getShort(ad) & 0xffff;
      boolean push16 = (h & 0xff00) == 0xb500 || ((h & 0xfe00) == 0xb400 && (h & 0x100)!=0);
      boolean push32 = h == 0xe92d && (mem.getShort(ad.add(2)) & 0x4000) != 0;
      if (!(push16 || push32)) continue;
      if (getFunctionContaining(ad) != null) continue;
      if (getInstructionContaining(ad) != null && getInstructionAt(ad) == null) continue;
      try { currentProgram.getProgramContext().setValue(tm, ad, ad, BigInteger.ONE); } catch (Exception e) { }
      if (getInstructionAt(ad) == null) {
        ArmDisassembleCommand cmd = new ArmDisassembleCommand(ad, null, true);
        cmd.applyTo(currentProgram, monitor);
      }
      createFunction(ad, null);
    }
    DecompInterface di = new DecompInterface();
    di.openProgram(currentProgram);
    PrintWriter pw = new PrintWriter(new FileWriter(out));
    for (Function f : currentProgram.getFunctionManager().getFunctions(sp.getAddress(lo), true)) {
      if (f.getEntryPoint().getOffset() >= hi) break;
      DecompileResults r = di.decompileFunction(f, 60, monitor);
      pw.println("// ==== " + f.getName() + " @ " + f.getEntryPoint());
      if (r != null && r.getDecompiledFunction() != null) pw.println(r.getDecompiledFunction().getC());
      else pw.println("// failed");
    }
    pw.close();
  }
}
