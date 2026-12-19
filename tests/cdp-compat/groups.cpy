      01  CUST-REC.
          05  CUST-ID          PIC 9(4).
          05  CUST-NAME.
              10  FIRST-NAME   PIC X(8).
              10  LAST-NAME    PIC X(8).
          05  CUST-ADDR.
              10  CITY         PIC X(8).
              10  POST.
                  15  ZIP      PIC 9(5).
          05  BALANCE          PIC S9(7)V99 COMP-3.
