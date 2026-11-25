MEMORY
{
  FLASH : ORIGIN = 0x00000000, LENGTH = 2036K
  /* 512K physical; the top is VPR saved context and protected RAM. */
  RAM   : ORIGIN = 0x20000000, LENGTH = 0x7fd40
}
