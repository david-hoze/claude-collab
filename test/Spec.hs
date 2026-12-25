module Main where

import Control.Exception (SomeException, try)
import Data.Aeson (eitherDecodeStrict', encode)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import qualified Data.Map.Strict as Map
import Data.Time (addUTCTime, diffUTCTime, getCurrentTime)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist,
                         removeDirectoryRecursive, removeFile, renameFile,
                         setCurrentDirectory, getCurrentDirectory,
                         getTemporaryDirectory)
import System.Exit (ExitCode(..), exitFailure)
import System.FilePath ((</>), (<.>))
import Data.List (isInfixOf, sort)
import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar)
import Control.Monad (forM, forM_)
import qualified Data.Aeson as A
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8)
import GHC.IO.Encoding (setFileSystemEncoding, setLocaleEncoding, utf8)
import System.Environment (setEnv, unsetEnv)
import System.IO (hFlush, stdout)
import System.Process (readProcessWithExitCode)

import ClaudeCollab.Board
import ClaudeCollab.Types
import ClaudeCollab.Git
import ClaudeCollab.Paths
import ClaudeCollab.Registry
import ClaudeCollab.Lock
import ClaudeCollab.Memory

-- Simple test framework
data TestResult = Pass | Fail String deriving (Show)

runTest :: String -> IO TestResult -> IO Bool
runTest name action = do
  putStr $ "  " ++ name ++ "... "
  hFlush stdout
  result <- try action :: IO (Either SomeException TestResult)
  case result of
    Left err -> do
      putStrLn $ "EXCEPTION: " ++ show err
      return False
    Right Pass -> do
      putStrLn "PASS"
      return True
    Right (Fail msg) -> do
      putStrLn $ "FAIL: " ++ msg
      return False

assert :: Bool -> String -> IO TestResult
assert True _    = return Pass
assert False msg = return (Fail msg)

-- Setup/teardown: create a temp dir and initialize structure
withTestDir :: (FilePath -> IO a) -> IO a
withTestDir action = do
  tmpBase <- getTemporaryDirectory
  let testDir = tmpBase </> "claude-collab-test"
  -- Clean up any previous run
  _ <- try (removeDirectoryRecursive testDir) :: IO (Either SomeException ())
  createDirectoryIfMissing True testDir

  origDir <- getCurrentDirectory
  setCurrentDirectory testDir

  -- Initialize git repo for tests that need it
  _ <- readProcessWithExitCode "git" ["init"] ""
  _ <- readProcessWithExitCode "git" ["config", "user.email", "test@test.com"] ""
  _ <- readProcessWithExitCode "git" ["config", "user.name", "Test"] ""
  -- Create an initial commit so HEAD exists
  writeFile "README.md" "test"
  _ <- readProcessWithExitCode "git" ["add", "README.md"] ""
  _ <- readProcessWithExitCode "git" ["commit", "-m", "initial"] ""

  result <- action testDir

  setCurrentDirectory origDir
  _ <- try (removeDirectoryRecursive testDir) :: IO (Either SomeException ())
  return result

main :: IO ()
main = setLocaleEncoding utf8 >> setFileSystemEncoding utf8 >> withTestDir (\_ -> do
  putStrLn "claude-collab test suite"
  putStrLn "========================"
  results <- sequence
    [ section "Lock" lockTests
    , section "Registry" registryTests
    , section "Reservations" reservationTests
    , section "Memory" memoryTests
    , section "Integration" integrationTests
    , section "End to end" endToEndTests
    ]
  let total = sum (map fst results)
      passed = sum (map snd results)
  putStrLn $ "\n" ++ show passed ++ "/" ++ show total ++ " tests passed."
  if passed == total then return () else exitFailure)

section :: String -> IO (Int, Int) -> IO (Int, Int)
section name action = do
  putStrLn $ "\n[" ++ name ++ "]"
  action

-- Lock tests
lockTests :: IO (Int, Int)
lockTests = do
  results <- sequence
    [ runTest "mkdir lock acquire and release" $ do
        let lockPath = ".claude/agents/test-lock"
        createDirectoryIfMissing True ".claude/agents"
        acquireLock lockPath 5.0
        exists <- doesDirectoryExist lockPath
        releaseLock lockPath
        existsAfter <- doesDirectoryExist lockPath
        assert (exists && not existsAfter) "lock should exist while held, not after"

    , runTest "mkdir lock with bracket" $ do
        let lockPath = ".claude/agents/test-lock2"
        createDirectoryIfMissing True ".claude/agents"
        withMkdirLock lockPath 5.0 $ do
          exists <- doesDirectoryExist lockPath
          assert exists "lock should exist inside bracket"
    ]
  return (length results, length (filter id results))

-- Memory: which commands need little, what they ask for, and whether there's room
memoryTests :: IO (Int, Int)
memoryTests = do
  results <- sequence
    [ runTest "commands known to need little go without a box" $ allAre True
        [ "ls -la", "cd /tmp && pwd", "git status --short; git log -3 | cat", "git -C /x --no-pager diff"
        , "cat a.txt | grep -c 'x; python3' > out 2>&1", "echo \"a && b\" 2>/dev/null", "A=1 B=2 echo hi"
        , "for i in 1 2; do sleep 1; done", "# python3 in a comment\nls", "free -m &> \"my file\""
        , "claude-collab board --last 5", "find . -name '*.hs'", "ls \\\n  -la", "if test -f x; then echo 'it''s'; fi", "" ]
    , runTest "anything else gets one" $ allAre False
        [ "python3 x.py", "ls; python3 x.py", "ls | sort", "echo $(python3 x.py)", "echo \"`big`\"", "echo \"$(big)\""
        , "cat <<E\nx\nE", "(big)", "ls & big", "ls\nbig", "$TOOL ls", "\"py\"thon3 x", "git gc", "git clone x", "git pull"
        , "find . -exec big {} +", "nice ls", "env ls", "X=1 big", "cat <(big)", "ls > >(big)", "ls > \"$(big)\"", "echo 'open"
        , "while big; do echo; done", "/tmp/ls", "eval ls", "ls 2>&1 | big", "echo a>b;big", "echo \\\"; big \\\"", "ls >&2 && big" ]
    , runTest "a project's own light commands" $
        assert (isLight ["gh run", "jq"] "gh run list | jq ." && not (isLight ["gh run", "jq"] "gh api x")) "more commands"
    , runTest "a command says how much it needs" $ do
        let asked = map memoryAsked ["# memory: 1200M\npython3 x", "x\n  #memory: 2 gb", "x # memory: 5M", "# memory: lots", "x"]
        assert (asked == [Just 1200, Just 2048, Nothing, Nothing, Nothing]) (show asked)
    , runTest "room: the free memory, less what the running ones may still take" $ do
        let s = defaultMemorySettings
            m free total boxes = missing s free total boxes 400
            got = [ m 1000 2000 [], m 300 2000 []
                  , m 1000 2000 [BoxUse "a" 800 0 1], m 700 2000 [BoxUse "a" 800 0 1]     -- a new one: it gets its 400 first
                  , m 700 2000 [BoxUse "a" 800 10 60], m 700 2000 [BoxUse "a" 800 350 60]  -- an old one: as much again
                  , m 1300 2000 [BoxUse "a" 1200 0 1], m 3000 1000 [BoxUse "a" 800 700 60] ]
        assert (got == [-600, 100, -200, 100, -290, 50, 300, 200]) (show got)
    , runTest "the box's line comes off again" $ do
        let line = boxLine "claudecollab-aaaaaaaa-5" 800 2000 <> "ls\npwd"
        assert (splitBox line == (Just "claudecollab-aaaaaaaa-5", "ls\npwd") && splitBox "ls" == (Nothing, "ls")
                && isLight [] line) (show (splitBox line))
    ]
  return (length results, length (filter id results))
  where allAre want cs = let wrong = filter ((/= want) . isLight []) cs in assert (null wrong) (show wrong)

-- Registry tests
registryTests :: IO (Int, Int)
registryTests = do
  createDirectoryIfMissing True ".claude/agents"

  results <- sequence
    [ runTest "read empty registry" $ do
        -- Remove if exists so we test the empty case
        _ <- try (removeFile registryPath) :: IO (Either SomeException ())
        reg <- readRegistry
        assert (Map.null reg) "empty registry should be empty map"

    , runTest "write and read registry" $ do
        let info = AgentInfo
              { agentStarted = read "2025-01-15 10:00:00 UTC"
              , agentStatus  = "active"
              , agentClaimed = Map.empty
              , agentName    = Nothing
              }
        let reg = Map.singleton "abc1" info
        writeRegistry reg
        reg' <- readRegistry
        assert (Map.size reg' == 1 && Map.member "abc1" reg')
          "should read back what was written"

    , runTest "modifyRegistry works" $ do
        result <- modifyRegistry $ \reg -> do
          let info = AgentInfo
                { agentStarted = read "2025-01-15 11:00:00 UTC"
                , agentStatus  = "active"
                , agentClaimed = Map.singleton "src/test.ts"
                    (ClaimState False Nothing)
                , agentName    = Nothing
                }
          return (Map.insert "d4e5" info reg, "inserted" :: String)
        reg <- readRegistry
        assert (result == "inserted" && Map.member "d4e5" reg)
          "modify should insert and return result"
    ]
  return (length results, length (filter id results))

-- Reservation helpers for tests
writeTestReservations :: Reservations -> IO ()
writeTestReservations res = do
  let tmpPath = reservationsPath <.> "tmp"
  BL.writeFile tmpPath (encode res)
  _ <- try (removeFile reservationsPath) :: IO (Either SomeException ())
  renameFile tmpPath reservationsPath

readTestReservations :: IO Reservations
readTestReservations = do
  result <- try (BS.readFile reservationsPath) :: IO (Either SomeException BS.ByteString)
  case result of
    Left _  -> return Map.empty
    Right bs -> case eitherDecodeStrict' bs of
      Left _  -> return Map.empty
      Right r -> return r

-- Reservation tests
reservationTests :: IO (Int, Int)
reservationTests = do
  createDirectoryIfMissing True ".claude/agents"

  -- Create resources.json
  BL.writeFile resourcesPath $ encode defaultResources
  -- Create empty reservations.json
  BL.writeFile reservationsPath $ encode (Map.empty :: Reservations)

  results <- sequence
    [ runTest "resources.json created with defaults" $ do
        _exists <- doesFileExist resourcesPath
        bs <- BS.readFile resourcesPath
        case eitherDecodeStrict' bs :: Either String Resources of
          Left err -> return $ Fail $ "decode error: " ++ err
          Right res -> assert (Map.member "test" res && Map.member "build" res && Map.member "install" res)
            "should have test, build, install resources"

    , runTest "reserve unreserved resource" $ do
        writeTestReservations Map.empty
        now <- getCurrentTime
        let r = Reservation "agent1" now 300 Nothing
        writeTestReservations (Map.singleton "test" r)
        res <- readTestReservations
        case Map.lookup "test" res of
          Nothing -> return $ Fail "test reservation not found"
          Just rv -> assert (resHolder rv == "agent1" && resTtl rv == 300)
            "should be reserved by agent1 with ttl 300"

    , runTest "release reservation" $ do
        now <- getCurrentTime
        let r = Reservation "agent1" now 300 Nothing
        writeTestReservations (Map.singleton "test" r)
        -- Release
        writeTestReservations Map.empty
        res <- readTestReservations
        assert (Map.null res) "reservations should be empty after release"

    , runTest "expired reservation detected" $ do
        now <- getCurrentTime
        let expired = Reservation "agent1" (addUTCTime (-400) now) 300 Nothing
        writeTestReservations (Map.singleton "test" expired)
        res <- readTestReservations
        case Map.lookup "test" res of
          Nothing -> return $ Fail "reservation not found"
          Just rv -> do
            let elapsed = realToFrac (now `diffUTCTime` resAcquired rv) :: Double
            assert (elapsed > fromIntegral (resTtl rv))
              "reservation should be expired"

    , runTest "reservation by different agent blocks" $ do
        now <- getCurrentTime
        let r = Reservation "agent1" now 300 Nothing
        writeTestReservations (Map.singleton "test" r)
        res <- readTestReservations
        case Map.lookup "test" res of
          Nothing -> return $ Fail "reservation not found"
          Just rv -> assert (resHolder rv /= "agent2")
            "agent2 should not hold the reservation"

    , runTest "renew atomically releases and re-reserves" $ do
        now <- getCurrentTime
        -- Agent1 holds the resource
        let r = Reservation "agent1" now 300 Nothing
        writeTestReservations (Map.singleton "test" r)
        -- Simulate what tryReserve does with renew=True:
        -- atomically delete agent1's reservation, then re-reserve
        res <- readTestReservations
        let res' = case Map.lookup "test" res of
              Just existing | resHolder existing == "agent1" -> Map.delete "test" res
              _ -> res
        -- Now the resource should be unreserved
        let unreserved = not (Map.member "test" res')
        -- Re-reserve with fresh TTL
        let r2 = Reservation "agent1" now 600 Nothing
        let res'' = Map.insert "test" r2 res'
        writeTestReservations res''
        final <- readTestReservations
        case Map.lookup "test" final of
          Nothing -> return $ Fail "reservation not found after renew"
          Just rv -> assert (unreserved && resHolder rv == "agent1" && resTtl rv == 600)
            "should have been released then re-reserved with new TTL"

    , runTest "reserve without renew refreshes TTL for same agent" $ do
        now <- getCurrentTime
        let r = Reservation "agent1" now 300 Nothing
        writeTestReservations (Map.singleton "test" r)
        -- Simulate what tryReserve does with renew=False (same holder -> refresh):
        res <- readTestReservations
        case Map.lookup "test" res of
          Nothing -> return $ Fail "reservation not found"
          Just existing | resHolder existing == "agent1" -> do
            let r2 = existing { resAcquired = now, resTtl = 600 }
            writeTestReservations (Map.insert "test" r2 res)
            final <- readTestReservations
            case Map.lookup "test" final of
              Nothing -> return $ Fail "reservation not found after refresh"
              Just rv -> assert (resHolder rv == "agent1" && resTtl rv == 600)
                "should have refreshed TTL without releasing"
          Just _ -> return $ Fail "unexpected holder"
    ]
  return (length results, length (filter id results))

-- Integration tests (using the command functions directly)
integrationTests :: IO (Int, Int)
integrationTests = do
  createDirectoryIfMissing True ".claude/agents"

  -- Reset registry for clean integration tests
  writeRegistry Map.empty

  results <- sequence
    [ runTest "claim unclaimed file succeeds" $ do
        -- Setup: register agent
        writeRegistry $ Map.singleton "agent1" AgentInfo
          { agentStarted = read "2025-01-15 10:00:00 UTC"
          , agentStatus  = "active"
          , agentClaimed = Map.empty
          , agentName    = Nothing
          }
        -- Manually do what cmdFilesClaim does internally
        modifyRegistry $ \reg -> do
          case Map.lookup "agent1" reg of
            Nothing -> return (reg, ())
            Just info -> do
              let newClaimed = Map.insert "src/auth.ts" (ClaimState False Nothing) (agentClaimed info)
              let newInfo = info { agentClaimed = newClaimed }
              return (Map.insert "agent1" newInfo reg, ())
        reg <- readRegistry
        case Map.lookup "agent1" reg of
          Nothing -> return $ Fail "agent1 not in registry"
          Just info -> assert (Map.member "src/auth.ts" (agentClaimed info))
            "src/auth.ts should be claimed"

    , runTest "claim conflict detected" $ do
        -- agent1 already has src/auth.ts from above
        reg <- readRegistry
        let otherAgents = Map.delete "agent2" reg
        let claimers = [ h | (h, info) <- Map.toList otherAgents
                           , Map.member "src/auth.ts" (agentClaimed info)
                       ]
        assert (not (null claimers)) "should detect conflict on src/auth.ts"

    , runTest "shared claim adds co-claim" $ do
        -- Add agent2 with a shared claim on src/auth.ts
        modifyRegistry $ \reg -> do
          let info = AgentInfo
                { agentStarted = read "2025-01-15 10:30:00 UTC"
                , agentStatus  = "active"
                , agentClaimed = Map.singleton "src/auth.ts" (ClaimState False Nothing)
                , agentName    = Nothing
                }
          return (Map.insert "agent2" info reg, ())
        reg <- readRegistry
        let agent1Has = maybe False (Map.member "src/auth.ts" . agentClaimed) (Map.lookup "agent1" reg)
        let agent2Has = maybe False (Map.member "src/auth.ts" . agentClaimed) (Map.lookup "agent2" reg)
        assert (agent1Has && agent2Has) "both agents should claim src/auth.ts"

    , runTest "agent with staged files can stage new unstaged claims" $ do
        -- Setup: agent with one file already staged, one new unstaged claim
        let claims = Map.fromList
              [ ("src/old.ts", ClaimState True (Just "old commit msg"))
              , ("src/new.ts", ClaimState False Nothing)
              ]
        writeRegistry $ Map.singleton "stageAgent" AgentInfo
          { agentStarted = read "2025-01-15 10:00:00 UTC"
          , agentStatus  = "active"
          , agentClaimed = claims
          , agentName    = Nothing
          }
        reg <- readRegistry
        case Map.lookup "stageAgent" reg of
          Nothing -> return $ Fail "stageAgent not in registry"
          Just info -> do
            let (staged, unstaged) = Map.partition claimStaged (agentClaimed info)
            let unstagedOnly = [fp | (fp, cs) <- Map.toList (agentClaimed info), not (claimStaged cs)]
            assert (Map.size staged == 1 && Map.size unstaged == 1
                    && unstagedOnly == ["src/new.ts"])
              "should have 1 staged and 1 unstaged claim, unstaged list should be [src/new.ts]"

    , runTest "solo commit with dirty file" $ do
        -- Create a file, add it as claimed
        writeFile "src_solo.ts" "content"
        _ <- readProcessWithExitCode "git" ["add", "src_solo.ts"] ""
        writeRegistry $ Map.singleton "solo1" AgentInfo
          { agentStarted = read "2025-01-15 10:00:00 UTC"
          , agentStatus  = "active"
          , agentClaimed = Map.singleton "src_solo.ts" (ClaimState False Nothing)
          , agentName    = Nothing
          }
        -- We can't easily test the full commit flow without capturing stdout,
        -- but we can verify the git operations work
        (code, _, _) <- readProcessWithExitCode "git" ["status", "--porcelain"] ""
        assert (code == ExitSuccess) "git status should succeed"
    ]
  return (length results, length (filter id results))

-- End-to-end tests: the real program, in the test repository

-- | Run claude-collab: its exit code, stdout and stderr.
collab :: [String] -> IO (ExitCode, String, String)
collab args = readProcessWithExitCode "claude-collab" args ""

-- | Run a hook the way Claude Code does, for a session and a tool input.
hook :: String -> T.Text -> [(T.Text, String)] -> IO (ExitCode, String, String)
hook event session input = readProcessWithExitCode "claude-collab" ["hook", event] $
  T.unpack $ decodeUtf8 $ BL.toStrict $ encode $ Map.fromList
    [ ("session_id" :: T.Text, A.toJSON session)
    , ("tool_input", A.toJSON (Map.fromList input)) ]

-- | With a computer of 3000 MB of memory, so many of them free, and no waiting.
withMemory :: Int -> IO a -> IO a
withMemory free action = do
  createDirectoryIfMissing True "memory-test"
  createDirectoryIfMissing True agentsBaseDir
  writeFile "memory-test/meminfo" ("MemTotal: 3072000 kB\nMemAvailable: " ++ show (free * 1024) ++ " kB\n")
  writeFile "memory-test/config.json" "{\"memory_limit\": {\"on\": true, \"wait_seconds\": 0}}"
  setEnv "CLAUDE_COLLAB_CONFIG" "memory-test/config.json"
  setEnv "CLAUDE_COLLAB_MEMORY_TEST" "memory-test"
  result <- action
  unsetEnv "CLAUDE_COLLAB_MEMORY_TEST"
  unsetEnv "CLAUDE_COLLAB_CONFIG"
  return result

-- | What a session is told after it ran a command.
newsFor :: T.Text -> String -> IO String
newsFor session command = (\(_, out, _) -> out) <$> hook "post-tool" session [("command", command)]

git' :: [String] -> IO String
git' args = do
  (_, out, _) <- readProcessWithExitCode "git" args ""
  return out

-- | The files in the last commit.
lastCommit :: IO [String]
lastCommit = sort . lines <$> git' ["show", "--name-only", "--format=", "HEAD"]

claimsOf :: T.Text -> IO [FilePath]
claimsOf hash = maybe [] (Map.keys . agentClaimed) . Map.lookup hash <$> readRegistry

-- | Start from committed files a, b and s, and agents aaaaaaaa and bbbbbbbb.
fresh :: IO TestResult -> IO TestResult
fresh test = do
  _ <- git' ["reset", "--hard", "--quiet"]
  _ <- try (removeDirectoryRecursive ".claude") :: IO (Either SomeException ())
  forM_ ["a.txt", "b.txt", "s.txt"] $ \f -> writeFile f "start\n"
  _ <- git' ["add", "-A"]
  _ <- git' ["commit", "--quiet", "--allow-empty", "-m", "start"]
  writeFile ".git/info/exclude" ".claude/\n"
  _ <- collab ["init", "aaaaaaaa", "--name", "A"]
  _ <- collab ["init", "bbbbbbbb", "--name", "B"]
  test

endToEndTests :: IO (Int, Int)
endToEndTests = do
  unsetEnv "CLAUDE_PROJECT_DIR"
  here <- getCurrentDirectory
  let e2e name = runTest name . fresh
      sessionA = "aaaaaaaa-1111"
      sessionB = "bbbbbbbb-2222"
      edit session f = hook "pre-edit" session [("file_path", here </> f)]
  results <- sequence
    [ runTest "git status -z output is parsed" $
        assert (parseGitStatus " M a b.txt\0?? n/\233.txt\0"
                == [GitFileStatus "M" "a b.txt", GitFileStatus "??" "n/\233.txt"])
          "should split entries and keep spaces"

    , runTest "paths become relative to the root" $ do
        root <- repoRoot
        createDirectoryIfMissing True "sub"
        a <- toRepoPath root (here </> "sub") (here </> "a.txt")
        b <- toRepoPath root (here </> "sub") "new.txt"
        c <- toRepoPath root (here </> "sub") (".." </> "a.txt")
        assert ([a, b, c] == ["a.txt", "sub/new.txt", "a.txt"]) (show [a, b, c])

    , e2e "a file claimed by the hook (absolute path) is committed" $ do
        appendFile "a.txt" "x\n"
        (code, _, err) <- edit sessionA "a.txt"
        _ <- collab ["commit", "A", "-m", "change a"]
        files <- lastCommit
        claims <- claimsOf "aaaaaaaa"
        assert (code == ExitSuccess && files == ["a.txt"] && null claims) (show (code, err, files, claims))

    , e2e "the hook stops an edit of another agent's file" $ do
        _ <- edit sessionA "a.txt"
        (code, _, err) <- edit sessionB "a.txt"
        (own, _, _) <- edit sessionA "a.txt"
        b <- claimsOf "bbbbbbbb"
        assert (code == ExitFailure 2 && "claimed by A," `isInfixOf` err
                && own == ExitSuccess && null b) (show (code, err, own, b))

    , e2e "each session claims for itself" $ do
        _ <- edit sessionA "a.txt"
        _ <- edit sessionB "b.txt"
        a <- claimsOf "aaaaaaaa"
        b <- claimsOf "bbbbbbbb"
        assert (a == ["a.txt"] && b == ["b.txt"]) (show (a, b))

    , e2e "one session's end leaves the other registered" $ do
        _ <- edit sessionB "b.txt"
        _ <- hook "session-end" sessionA []
        reg <- readRegistry
        b <- claimsOf "bbbbbbbb"
        assert (Map.keys reg == ["bbbbbbbb"] && b == ["b.txt"]) (show (Map.keys reg, b))

    , e2e "starting again keeps the claims" $ do
        _ <- edit sessionA "a.txt"
        (_, out, _) <- hook "session-start" sessionA []
        a <- claimsOf "aaaaaaaa"
        assert (a == ["a.txt"] && "you are A " `isInfixOf` out) (show (a, out))

    , e2e "the hook skips ignored files and files outside" $ do
        writeFile ".git/info/exclude" ".claude/\n*.log\n"
        (c1, _, _) <- edit sessionA "x.log"
        (c2, _, _) <- hook "pre-edit" sessionA [("file_path", here </> ".." </> "outside.txt")]
        a <- claimsOf "aaaaaaaa"
        assert (c1 == ExitSuccess && c2 == ExitSuccess && null a) (show (c1, c2, a))

    , e2e "a plain git commit releases the agent's files" $ do
        _ <- edit sessionA "a.txt"
        _ <- edit sessionB "b.txt"
        appendFile "a.txt" "x\n"
        _ <- git' ["commit", "-am", "plain"]
        _ <- hook "post-bash" sessionA [("command", "git commit -am plain")]
        a <- claimsOf "aaaaaaaa"
        b <- claimsOf "bbbbbbbb"
        assert (null a && b == ["b.txt"]) (show (a, b))

    , e2e "me is the session running the command" $ do
        setEnv "CLAUDE_CODE_SESSION_ID" "cccccccc-3333"
        (code, out, _) <- collab ["files", "claim", "me", "a.txt"]
        unsetEnv "CLAUDE_CODE_SESSION_ID"
        c <- claimsOf "cccccccc"
        assert (code == ExitSuccess && c == ["a.txt"]) (show (code, out, c))

    , e2e "new files in new folders, with spaces and accents, are committed" $ do
        createDirectoryIfMissing True ("new" </> "deep")
        let names = ["new/deep/a file.txt", "new/deep/caf\233.txt"]
        forM_ names $ \f -> writeFile f "x"
        _ <- collab (["files", "claim", "A"] ++ names)
        (code, out, _) <- collab ["commit", "A", "-m", "new"]
        n <- length <$> lastCommit
        assert (code == ExitSuccess && n == 2) (show (code, out, n))

    , e2e "deleted and moved files are committed" $ do
        _ <- git' ["mv", "a.txt", "moved.txt"]
        removeFile "b.txt"
        _ <- collab ["files", "claim", "A", "a.txt", "moved.txt", "b.txt"]
        (code, out, _) <- collab ["commit", "A", "-m", "move and delete"]
        st <- git' ["status", "--porcelain"]
        assert (code == ExitSuccess && null st) (show (code, out, st))

    , e2e "another agent's staged files stay out of a commit" $ do
        appendFile "a.txt" "x\n"
        appendFile "b.txt" "x\n"
        _ <- git' ["add", "b.txt"]
        _ <- collab ["files", "claim", "A", "a.txt"]
        _ <- collab ["commit", "A", "-m", "only a"]
        files <- lastCommit
        staged <- git' ["diff", "--cached", "--name-only"]
        assert (files == ["a.txt"] && staged == "b.txt\n") (show (files, staged))

    , e2e "commands work from a subfolder" $ do
        createDirectoryIfMissing True "sub"
        writeFile ("sub" </> "f.txt") "x"
        setCurrentDirectory "sub"
        _ <- collab ["files", "claim", "A", "f.txt"]
        (code, out, _) <- collab ["commit", "A", "-m", "from sub"]
        setCurrentDirectory here
        files <- lastCommit
        assert (code == ExitSuccess && files == ["sub/f.txt"]) (show (code, out, files))

    , e2e "a shared file waits for both, and takes along what was staged with it" $ do
        appendFile "s.txt" "A\n"
        appendFile "a.txt" "A\n"
        _ <- collab ["files", "claim", "A", "s.txt", "a.txt"]
        (refused, _, _) <- collab ["files", "claim", "B", "s.txt"]
        _ <- collab ["files", "claim", "B", "s.txt", "--shared"]
        _ <- collab ["commit", "A", "-m", "A part"]
        before <- git' ["log", "-1", "--format=%s"]
        (again, _, _) <- collab ["commit", "A", "-m", "again"]
        appendFile "s.txt" "B\n"
        _ <- collab ["commit", "B", "-m", "B part"]
        files <- lastCommit
        msg <- git' ["log", "-1", "--format=%B"]
        a <- claimsOf "aaaaaaaa"
        b <- claimsOf "bbbbbbbb"
        assert (refused == ExitFailure 1 && before == "start\n" && again == ExitFailure 1
                && files == ["a.txt", "s.txt"] && "A part" `isInfixOf` msg
                && "B part" `isInfixOf` msg && null a && null b)
          (show (refused, before, again, files, msg, a, b))

    , e2e "staged files can be committed when the other agent has left" $ do
        appendFile "s.txt" "A\n"
        _ <- collab ["files", "claim", "A", "s.txt"]
        _ <- collab ["files", "claim", "B", "s.txt", "--shared"]
        _ <- collab ["commit", "A", "-m", "A part"]
        _ <- collab ["cleanup", "B"]
        (code, out, _) <- collab ["commit", "A", "-m", "finish"]
        files <- lastCommit
        assert (code == ExitSuccess && files == ["s.txt"]) (show (code, out, files))

    , e2e "claims made at the same moment are all kept" $ do
        done <- forM [1 .. 20 :: Int] $ \i -> do
          v <- newEmptyMVar
          _ <- forkIO (collab ["files", "claim", "A", "f" ++ show i] >>= putMVar v)
          return v
        mapM_ takeMVar done
        n <- length <$> claimsOf "aaaaaaaa"
        assert (n == 20) (show n ++ " of 20 kept")

    , e2e "a busy resource times out with exit code 2" $ do
        _ <- collab ["reserve", "A", "build"]
        (code, _, _) <- collab ["reserve", "B", "build", "--timeout", "1"]
        assert (code == ExitFailure 2) (show code)

    , e2e "an expired reservation isn't taken over while its holder is there" $ do
        now <- getCurrentTime
        writeTestReservations (Map.singleton "build" (Reservation "aaaaaaaa" (addUTCTime (-400) now) 300 Nothing))
        (_, listed, _) <- collab ["reservations"]
        (code, out, _) <- collab ["reserve", "B", "build"]
        _ <- collab ["cleanup", "A"]
        (after, _, _) <- collab ["reserve", "B", "build"]
        assert ("expired" `isInfixOf` listed && code == ExitFailure 1
                && "stale_reservation" `isInfixOf` out && after == ExitSuccess)
          (show (listed, code, out, after))

    , e2e "a command gets a memory limit, and nothing else in it changes" $ withMemory 2000 $ do
        (code, out, _) <- hook "pre-shell" sessionA [("command", "cd x\npython3 y"), ("description", "d")]
        (_, light, _) <- hook "pre-shell" sessionA [("command", "ls")]
        (_, big, _) <- hook "pre-shell" sessionA [("command", "# memory: 1000M\nbig")]
        _ <- collab ["config", "memory-limit", "off"]
        (_, off, _) <- hook "pre-shell" sessionA [("command", "big")]
        assert (code == ExitSuccess && all (`isInfixOf` out) ["updatedInput", "claude-collab box claudecollab-aaaaaaaa-", " 800 1800\\ncd x\\npython3 y\"", "\"description\":\"d\""]
                && not ("permissionDecision" `isInfixOf` out) && null light && " 1000 1800\\n" `isInfixOf` big && null off)
          (show (out, light, big, off))

    , e2e "without room a command is turned down, and says who has the memory" $ withMemory 600 $ do
        let box = "memory-test/boxes/claudecollab-bbbbbbbb-1.scope"
        createDirectoryIfMissing True box
        writeFile (box </> "memory.max") "838860800\n"
        writeFile (box </> "memory.stat") "anon 524288000\nfile 999999999\nshmem 0\n"
        (code, out, _) <- hook "pre-shell" sessionA [("command", "big")]
        (_, more, _) <- hook "pre-shell" sessionA [("command", "# memory: 5G\nbig")]
        (_, light, _) <- hook "pre-shell" sessionA [("command", "ls")]
        removeDirectoryRecursive "memory-test/boxes"
        (_, after, _) <- hook "pre-shell" sessionA [("command", "big")]
        assert (code == ExitSuccess && all (`isInfixOf` out) ["\"deny\"", "B with 500 MB (up to 800 MB)", "Free now: 600 MB"]
                && "asks for 5120 MB" `isInfixOf` more && null light && "updatedInput" `isInfixOf` after)
          (show (out, more, light, after))

    , e2e "the memory limit is off until the user turns it on, and keeps their settings" $ withMemory 2000 $ do
        let file = "memory-test/config.json"
            limited = (\(_, out, _) -> "updatedInput" `isInfixOf` out) <$> hook "pre-shell" sessionA [("command", "big")]
            switch s = collab ["config", "memory-limit", s]
        removeFile file
        _ <- collab ["install"]
        new <- (,) <$> limited <*> doesFileExist file
        _ <- switch "on"
        on <- limited
        writeFile file "{\"mine\": 1, \"memory_limit\": {\"on\": true, \"light\": [\"jq\"], \"limit_mb\": 500}}"
        _ <- switch "off"
        off <- (,) <$> limited <*> readMemorySettings
        other <- ("\"mine\"" `isInfixOf`) . T.unpack . decodeUtf8 <$> BS.readFile file
        writeFile file "{broken"
        (code, _, _) <- switch "on"
        broken <- (,) <$> limited <*> (BS.readFile file)
        let s = snd off
        assert (new == (False, False) && on && not (fst off) && not (memOn s) && memLight s == ["jq"] && memLimit s == 500
                && other && code == ExitFailure 1 && broken == (False, "{broken"))
          (show (new, on, off, other, code, broken))

    , e2e "the board knows a boxed git command too" $ do
        appendFile "a.txt" "x\n"
        _ <- git' ["commit", "-qam", "boxed one"]
        _ <- newsFor sessionA "claude-collab box claudecollab-aaaaaaaa-1 800 1800\ngit commit -qam 'boxed one'"
        b <- newsFor sessionB "ls"
        assert ("] A committed " `isInfixOf` b && "boxed one" `isInfixOf` b) (show b)

    , e2e "install keeps existing settings, and a second run changes nothing" $ do
        createDirectoryIfMissing True ".claude/hooks"
        writeFile ".claude/hooks/pre-edit-claim.sh" "old"
        writeFile ".claude/settings.json" $
          "{\"model\":\"x\",\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"mine\"}]},"
          ++ "{\"matcher\":\"Edit|Write\",\"command\":\"bash .claude/hooks/pre-edit-claim.sh\"}]}}"
        (code, out, _) <- collab ["install"]
        let files = [".claude/settings.json", "CLAUDE.md", ".gitignore", "CLAUDE_COLLAB.md"]
        first <- mapM BS.readFile files
        _ <- collab ["install"]
        second <- mapM BS.readFile files
        settings <- readFile ".claude/settings.json"
        oldScript <- doesFileExist ".claude/hooks/pre-edit-claim.sh"
        assert (code == ExitSuccess && first == second && not oldScript
                && all (`isInfixOf` settings) ["\"model\"", "\"mine\"", "hook pre-edit", "hook pre-shell", "Bash(claude-collab box:*)", "hook session-end"]
                && not ("pre-edit-claim.sh" `isInfixOf` settings))
          (show (code, out, settings))

    , e2e "install completes the .gitignore and the hooks of version 0.2" $ do
        _ <- collab ["install"]
        writeFile ".gitignore" ".claude/agents/registry.json\nmine"
        writeFile ".claude/settings.json" "{\"hooks\":{\"PostToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"claude-collab hook post-bash\"}]}]}}"
        _ <- collab ["install"]
        ignored <- lines <$> readFile ".gitignore"
        settings <- readFile ".claude/settings.json"
        assert (all (`elem` ignored) ["mine", ".claude/agents/board.json"]
                && length (filter (== ".claude/agents/registry.json") ignored) == 1
                && all (`isInfixOf` settings) ["hook post-tool", "hook prompt", "PostToolUseFailure"]
                && not ("post-bash" `isInfixOf` settings))
          (show (ignored, settings))

    , runTest "git's log lines are read, and only the new ones are news" $ do
        let line t = "aaa bbb Some Name <x@y.z> " <> t <> " +0200\tcommit: a: b"
            entries = [ e | Just e <- map parseLogLine ["junk", line "3", line "2", line "1"] ]
            times mark = map leTime (entriesSince mark entries)
        assert (entries !! 0 == LogEntry "aaa" "bbb" 3 "commit: a: b"
                && times Nothing == [1, 2, 3]
                && times (Just (entryKey (entries !! 1))) == [3]
                && times (Just "gone gone 1") == [2, 3])
          (show entries)

    , e2e "a post reaches every other agent once" $ do
        (code, _, _) <- collab ["post", "A", "I'm", "changing caf\233"]
        own <- newsFor sessionA "ls"
        b1 <- newsFor sessionB "ls"
        b2 <- newsFor sessionB "ls"
        (_, listed, _) <- collab ["board"]
        assert (code == ExitSuccess && not ("changing" `isInfixOf` own)
                && "A: I'm changing caf\233" `isInfixOf` b1 && "PostToolUse" `isInfixOf` b1
                && null b2 && "A: I'm changing" `isInfixOf` listed)
          (show (code, own, b1, b2, listed))

    , e2e "a prompt brings the news too, and a subagent doesn't take them" $ do
        _ <- newsFor sessionB "ls"
        _ <- collab ["post", "A", "hello"]
        (_, sub, _) <- readProcessWithExitCode "claude-collab" ["hook", "post-tool"]
          "{\"session_id\":\"bbbbbbbb-2222\",\"agent_id\":\"x\",\"tool_input\":{\"command\":\"ls\"}}"
        (_, out, _) <- hook "prompt" sessionB []
        assert (null sub && "A: hello" `isInfixOf` out && "UserPromptSubmit" `isInfixOf` out) (show (sub, out))

    , e2e "a commit through the tool is on the board, with its files" $ do
        appendFile "a.txt" "x\n"
        _ <- collab ["files", "claim", "A", "a.txt"]
        _ <- collab ["commit", "A", "-m", "change a"]
        own <- newsFor sessionA "claude-collab commit me"
        b <- newsFor sessionB "ls"
        assert ("] A committed " `isInfixOf` b && "change a" `isInfixOf` b && "Files: a.txt" `isInfixOf` b
                && not ("change a" `isInfixOf` own)) (show (own, b))

    , e2e "git's own commands are seen, by whom if the command says so" $ do
        appendFile "a.txt" "x\n"
        _ <- git' ["commit", "-qam", "plain one"]
        _ <- newsFor sessionA "git commit -qam 'plain one'"
        appendFile "a.txt" "y\n"
        _ <- git' ["commit", "-qam", "from outside"]
        b <- newsFor sessionB "ls"
        assert ("] A committed " `isInfixOf` b && "plain one" `isInfixOf` b
                && "] someone committed " `isInfixOf` b) (show b)

    , e2e "a push and a pull are seen" $ do
        branch <- takeWhile (/= '\n') <$> git' ["symbolic-ref", "--short", "HEAD"]
        let remote = here ++ "-remote.git"
            other = here ++ "-clone"
            inOther args = git' (["-C", other, "-c", "user.name=O", "-c", "user.email=o@o.o"] ++ args)
            clean = forM_ [remote, other] $ \d -> try (removeDirectoryRecursive d) :: IO (Either SomeException ())
        clean
        _ <- git' ["init", "--quiet", "--bare", remote]
        _ <- git' ["remote", "add", "origin", remote]
        _ <- git' ["push", "--quiet", "-u", "origin", branch]
        _ <- newsFor sessionA "git push -u origin"
        b <- newsFor sessionB "ls"
        _ <- git' ["clone", "--quiet", "-b", branch, remote, other]
        writeFile (other </> "theirs.txt") "x"
        _ <- inOther ["add", "-A"]
        _ <- inOther ["commit", "--quiet", "-m", "theirs"]
        _ <- inOther ["push", "--quiet", "origin", branch]
        _ <- git' ["pull", "--quiet", "--ff-only"]
        _ <- newsFor sessionB "cd x && git pull --ff-only"
        a <- newsFor sessionA "ls"
        _ <- git' ["remote", "remove", "origin"]
        clean
        assert (("] A pushed to origin/" ++ branch) `isInfixOf` b
                && "] B pulled" `isInfixOf` a && "theirs.txt" `isInfixOf` a && not ("pushed" `isInfixOf` a))
          (show (b, a))

    , e2e "a switched branch and a hard reset are seen" $ do
        _ <- newsFor sessionB "ls"
        branch <- takeWhile (/= '\n') <$> git' ["symbolic-ref", "--short", "HEAD"]
        _ <- git' ["checkout", "--quiet", "-B", "side"]
        _ <- git' ["checkout", "--quiet", branch]
        _ <- git' ["reset", "--hard", "--quiet"]
        _ <- newsFor sessionA "git checkout -B side; git checkout -; git reset --hard"
        b <- newsFor sessionB "ls"
        assert (("] A changed what this folder is on, moving from " ++ branch ++ " to side") `isInfixOf` b
                && "] A ran git reset" `isInfixOf` b) (show b)

    , e2e "a new session catches up, and the others hear who comes and goes" $ do
        _ <- collab ["post", "A", "earlier message"]
        (_, start, _) <- hook "session-start" "dddddddd-4444" []
        _ <- hook "session-end" "dddddddd-4444" []
        b <- newsFor sessionB "ls"
        assert ("A: earlier message" `isInfixOf` start
                && all (`isInfixOf` b) ["agent-dddddddd joined", "agent-dddddddd left"]) (show (start, b))

    , e2e "only who wanted a resource hears it's free" $ do
        _ <- hook "session-start" "dddddddd-4444" []
        _ <- collab ["reserve", "A", "build"]
        _ <- collab ["reserve", "B", "build", "--timeout", "0"]
        _ <- collab ["release", "A", "build"]
        b <- newsFor sessionB "ls"
        d <- newsFor "dddddddd-4444" "ls"
        assert ("A released build" `isInfixOf` b && not ("released" `isInfixOf` d)) (show (b, d))

    , e2e "posts made at the same moment are all kept" $ do
        done <- forM [1 .. 20 :: Int] $ \i -> do
          v <- newEmptyMVar
          _ <- forkIO (collab ["post", "A", "number " ++ show i] >>= putMVar v)
          return v
        mapM_ takeMVar done
        posts <- filter ((== "message") . postKind) . boardPosts <$> readBoard
        assert (length posts == 20 && length (Map.fromList [ (postId p, ()) | p <- posts ]) == 20) (show (length posts))
    ]
  return (length results, length (filter id results))
