#include <stdio.h>
#include <windows.h>

/* argv[1]: the pidfile to poll for (the fixture writes its own pid there,
   first thing). This process is never monitored and never touches
   io-mon: it is a second, independent process, so `runMonitored`'s wait
   for the fixture stays on the test's own main thread exactly as
   `io_mon.runMonitored` is designed to be called, and the kill itself
   runs no code inside the fixture at all. */
int main(int argc, char** argv) {
  unsigned long pid = 0;
  for (int tries = 0; tries < 2000 && pid == 0; tries++) {
    FILE* f = fopen(argv[1], "r");
    if (f) {
      fscanf(f, "%lu", &pid);
      fclose(f);
    }
    if (pid == 0) Sleep(5);
  }
  if (pid == 0) return 1;
  /* The fixture sleeps 300 ms before touching anything the monitor would
     see; 450 ms from here gives its settling call, its target read and
     its output write time to all have happened, well before its OWN
     10 s final sleep would let it exit on its own. */
  Sleep(450);
  HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, pid);
  if (h) {
    TerminateProcess(h, 137);
    CloseHandle(h);
  }
  return 0;
}
