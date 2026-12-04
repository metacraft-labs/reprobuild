#include <stdio.h>
#include <windows.h>

/* argv[1]: a pidfile this process writes its own pid to, FIRST, so an
   outside killer can find it (io-mon's own Windows launcher gives no
   live handle to the caller: it spawns and waits in one call, so the
   kill cannot come through it -- it has to come through a pid this
   process names itself).
   argv[2]: a throwaway file to open+close, settling the start-up batch.
   argv[3]: the input to read (the one the canary means to lose).
   argv[4]: an output path to write, then the fixture waits to be killed. */
int main(int argc, char** argv) {
  FILE* p = fopen(argv[1], "w");
  if (p) {
    fprintf(p, "%lu", (unsigned long)GetCurrentProcessId());
    fclose(p);
  }
  Sleep(300);
  FILE* s = fopen(argv[2], "rb");
  if (s) fclose(s);
  FILE* f = fopen(argv[3], "rb");
  char buf[64];
  if (f) {
    fread(buf, 1, sizeof(buf), f);
  }
  FILE* o = fopen(argv[4], "wb");
  if (o) {
    fwrite("done\\n", 1, 5, o);
    fclose(o);
  }
  Sleep(10000);
  return 0;
}
