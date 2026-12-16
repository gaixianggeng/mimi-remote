-------------------- MODULE ForegroundCredentialRestore ---------------------
EXTENDS Naturals

CONSTANTS PassOriginGeneration, CheckCancellationInRestore, MaxGen
ASSUME /\ PassOriginGeneration \in BOOLEAN
       /\ CheckCancellationInRestore \in BOOLEAN
       /\ MaxGen \in Nat
       /\ MaxGen >= 3

Tasks == {1, 2}
ScenePhases == {"active", "background"}
TaskStates == {"idle", "reconciling", "awaiting_clear", "reading_keychain", "done"}

VARIABLES
    scenePhase,
    credGen,
    tokenInMemory,
    suspendedFlag,
    clearingVault,
    publishedOriginGen,
    publishedByCanceled,
    taskState,
    taskCanceled,
    taskOriginGen,
    taskCapturedGen

vars == <<scenePhase, credGen, tokenInMemory, suspendedFlag, clearingVault,
          publishedOriginGen, publishedByCanceled, taskState, taskCanceled,
          taskOriginGen, taskCapturedGen>>

(* ios/MimiRemote/Sources/RootView.swift & AppStore.swift:
   App starts active with credentials loaded at credentialLifecycleGeneration = 1. *)
Init ==
    /\ scenePhase = "active"
    /\ credGen = 1
    /\ tokenInMemory = TRUE
    /\ suspendedFlag = FALSE
    /\ clearingVault = FALSE
    /\ publishedOriginGen = 1
    /\ publishedByCanceled = FALSE
    /\ taskState = [t \in Tasks |-> "idle"]
    /\ taskCanceled = [t \in Tasks |-> FALSE]
    /\ taskOriginGen = [t \in Tasks |-> 0]
    /\ taskCapturedGen = [t \in Tasks |-> 0]

(* RootView.onChange(scenePhase == .background):
   Cancels foregroundResumeTask and calls appStore.suspendCredentialsForBackground(). *)
EnterBackground ==
    /\ scenePhase = "active"
    /\ credGen < MaxGen
    /\ scenePhase' = "background"
    /\ credGen' = credGen + 1
    /\ tokenInMemory' = FALSE
    /\ suspendedFlag' = TRUE
    /\ clearingVault' = TRUE
    /\ taskCanceled' = [t \in Tasks |-> IF taskState[t] \notin {"idle", "done"}
                                        THEN TRUE
                                        ELSE taskCanceled[t]]
    /\ UNCHANGED <<publishedOriginGen, publishedByCanceled, taskState,
                   taskOriginGen, taskCapturedGen>>

(* AppStore.credentialSuspensionTask finishes vault.clearMemory(). *)
FinishVaultClear ==
    /\ clearingVault
    /\ clearingVault' = FALSE
    /\ UNCHANGED <<scenePhase, credGen, tokenInMemory, suspendedFlag,
                   publishedOriginGen, publishedByCanceled, taskState,
                   taskCanceled, taskOriginGen, taskCapturedGen>>

(* RootView.onChange(scenePhase == .active):
   Begins a new foreground resume task t capturing the scene's credential generation. *)
EnterForeground(t) ==
    /\ t \in Tasks
    /\ scenePhase = "background"
    /\ taskState[t] = "idle"
    /\ scenePhase' = "active"
    /\ taskState' = [taskState EXCEPT ![t] = "reconciling"]
    /\ taskCanceled' = [taskCanceled EXCEPT ![t] = FALSE]
    /\ taskOriginGen' = [taskOriginGen EXCEPT ![t] = credGen]
    /\ taskCapturedGen' = [taskCapturedGen EXCEPT ![t] = 0]
    /\ UNCHANGED <<credGen, tokenInMemory, suspendedFlag, clearingVault,
                   publishedOriginGen, publishedByCanceled>>

(* RootView cancels foregroundResumeTask without advancing credGen
   (e.g., activeConnectionProfileID or hasNoConfiguredHost change). *)
CancelInFlightTask(t) ==
    /\ t \in Tasks
    /\ taskState[t] \in {"reconciling", "awaiting_clear", "reading_keychain"}
    /\ ~taskCanceled[t]
    /\ taskCanceled' = [taskCanceled EXCEPT ![t] = TRUE]
    /\ UNCHANGED <<scenePhase, credGen, tokenInMemory, suspendedFlag,
                   clearingVault, publishedOriginGen, publishedByCanceled,
                   taskState, taskOriginGen, taskCapturedGen>>

(* lockScreenApprovalStore.reconcileDeliveredNotifications() returns and
   performForegroundResume invokes appStore.restoreCredentialsForForeground().
   - Pre-fix (PassOriginGeneration = FALSE): does not check Task.isCancelled or
     origin generation before calling restoreCredentialsForForeground(), which
     reads the latest credGen (even after backgrounding!).
   - Fixed (PassOriginGeneration = TRUE): checks cancellation + origin generation
     and passes expectedLifecycleGeneration = taskOriginGen[t]. *)
FinishReconcile(t) ==
    /\ t \in Tasks
    /\ taskState[t] = "reconciling"
    /\ IF PassOriginGeneration
          THEN IF taskCanceled[t] \/ taskOriginGen[t] # credGen
                  THEN /\ taskState' = [taskState EXCEPT ![t] = "done"]
                       /\ UNCHANGED taskCapturedGen
                  ELSE /\ taskState' = [taskState EXCEPT ![t] = "awaiting_clear"]
                       /\ taskCapturedGen' = [taskCapturedGen EXCEPT ![t] = taskOriginGen[t]]
          ELSE IF CheckCancellationInRestore /\ taskCanceled[t]
                  THEN /\ taskState' = [taskState EXCEPT ![t] = "done"]
                       /\ UNCHANGED taskCapturedGen
                  ELSE /\ taskState' = [taskState EXCEPT ![t] = "awaiting_clear"]
                       /\ taskCapturedGen' = [taskCapturedGen EXCEPT ![t] = credGen]
    /\ UNCHANGED <<scenePhase, credGen, tokenInMemory, suspendedFlag,
                   clearingVault, publishedOriginGen, publishedByCanceled,
                   taskCanceled, taskOriginGen>>

(* AppStore.restoreCredentialsForForeground resumes after await suspensionTask?.value. *)
FinishAwaitClear(t) ==
    /\ t \in Tasks
    /\ taskState[t] = "awaiting_clear"
    /\ ~clearingVault
    /\ IF (CheckCancellationInRestore /\ taskCanceled[t]) \/ taskCapturedGen[t] # credGen
          THEN taskState' = [taskState EXCEPT ![t] = "done"]
          ELSE taskState' = [taskState EXCEPT ![t] = "reading_keychain"]
    /\ UNCHANGED <<scenePhase, credGen, tokenInMemory, suspendedFlag,
                   clearingVault, publishedOriginGen, publishedByCanceled,
                   taskCanceled, taskOriginGen, taskCapturedGen>>

(* AppStore.restoreCredentialsForForeground resumes after await credentialVault.token(for:). *)
FinishKeychainRead(t) ==
    /\ t \in Tasks
    /\ taskState[t] = "reading_keychain"
    /\ taskState' = [taskState EXCEPT ![t] = "done"]
    /\ IF (CheckCancellationInRestore /\ taskCanceled[t]) \/ taskCapturedGen[t] # credGen
          THEN UNCHANGED <<tokenInMemory, suspendedFlag, publishedOriginGen, publishedByCanceled>>
          ELSE /\ tokenInMemory' = TRUE
               /\ suspendedFlag' = FALSE
               /\ publishedOriginGen' = taskOriginGen[t]
               /\ publishedByCanceled' = (publishedByCanceled \/ taskCanceled[t])
    /\ UNCHANGED <<scenePhase, credGen, clearingVault, taskCanceled,
                   taskOriginGen, taskCapturedGen>>

Next ==
    \/ EnterBackground
    \/ FinishVaultClear
    \/ \E t \in Tasks : EnterForeground(t)
    \/ \E t \in Tasks : CancelInFlightTask(t)
    \/ \E t \in Tasks : FinishReconcile(t)
    \/ \E t \in Tasks : FinishAwaitClear(t)
    \/ \E t \in Tasks : FinishKeychainRead(t)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ scenePhase \in ScenePhases
    /\ credGen \in 1..MaxGen
    /\ tokenInMemory \in BOOLEAN
    /\ suspendedFlag \in BOOLEAN
    /\ clearingVault \in BOOLEAN
    /\ publishedOriginGen \in 1..MaxGen
    /\ publishedByCanceled \in BOOLEAN
    /\ taskState \in [Tasks -> TaskStates]
    /\ taskCanceled \in [Tasks -> BOOLEAN]
    /\ taskOriginGen \in [Tasks -> 0..MaxGen]
    /\ taskCapturedGen \in [Tasks -> 0..MaxGen]

(* Credentials cleared on backgrounding must never be republished while still in background. *)
NoCredentialsPublishedInBackground ==
    scenePhase = "background" => (~tokenInMemory /\ suspendedFlag)

(* Loaded in-memory credentials always originate from the current credential lifecycle generation. *)
RestoredTokenMatchesCurrentGeneration ==
    tokenInMemory => (publishedOriginGen = credGen)

(* A canceled foreground restore task never publishes credentials into memory. *)
CanceledTaskNeverPublishes ==
    ~publishedByCanceled

=============================================================================
