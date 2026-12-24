module ClaudeCollab.Commands
  ( cmdInit
  , cmdFilesClaim
  , cmdFilesUnclaim
  , cmdFilesStatus
  , cmdCommit
  , cmdReserve
  , cmdRelease
  , cmdReservations
  , cmdList
  , cmdCleanup
  , cmdTee
  , cmdPost
  , cmdBoard
  -- For the hooks
  , ClaimResult(..)
  , claimFiles
  , removeAgent
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, try)
import Control.Monad (when)
import Data.Aeson (Value, eitherDecodeStrict', encode, object, (.=))
import Data.List (nub)
import Data.Maybe (fromMaybe)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Lazy.Char8 as BL8
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (encodeUtf8)
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Numeric (showHex)
import System.Directory (createDirectoryIfMissing, doesFileExist,
                         removeDirectoryRecursive, renameFile)
import System.Exit (ExitCode(..), exitWith)
import System.FilePath ((<.>))
import System.IO (hFlush, hPutStrLn, stderr, stdin, stdout)
import qualified Data.ByteString.Char8 as BS8

import ClaudeCollab.Board
import ClaudeCollab.Git
import ClaudeCollab.Lock
import ClaudeCollab.Paths
import ClaudeCollab.Registry
import ClaudeCollab.Types

-- Helpers

printJSON :: BL8.ByteString -> IO ()
printJSON bs = BL8.putStrLn bs >> hFlush stdout

exitWithCode :: Int -> IO a
exitWithCode n = exitWith (if n == 0 then ExitSuccess else ExitFailure n)

printError :: String -> IO ()
printError = hPutStrLn stderr

jsonError :: Text -> IO ()
jsonError msg = printJSON $ encode $ object ["ok" .= False, "error" .= msg]

-- | Generate an 8-character hex hash from the time, in microseconds.
generateHash :: IO Text
generateHash = do
  now <- getPOSIXTime
  let micros = floor (now * 1000000) :: Integer
      hex = showHex (micros `mod` (16 ^ (8 :: Int))) ""
  pure (T.pack (replicate (8 - length hex) '0' ++ hex))

-- | Initialize an agent
cmdInit :: Maybe Text -> Maybe Text -> IO ()
cmdInit mbHash mbName = do
  hash <- case mbHash of
    Just h  -> pure h
    Nothing -> generateHash
  -- Create directories
  createDirectoryIfMissing True (agentDir hash)

  -- Create resources.json with defaults if it doesn't exist
  resExists <- doesFileExist resourcesPath
  if not resExists
    then BL.writeFile resourcesPath (encode defaultResources)
    else return ()

  -- Create reservations.json as {} if it doesn't exist
  revExists <- doesFileExist reservationsPath
  if not revExists
    then BL.writeFile reservationsPath (encode (Map.empty :: Reservations))
    else return ()

  registerAgent hash mbName
  -- A name asked for here replaces an earlier one
  case mbName of
    Nothing -> return ()
    Just _  -> modifyRegistry $ \reg ->
      return (Map.adjust (\info -> info { agentName = mbName }) hash reg, ())

  -- Print result
  printJSON $ encode $ object $
    [ "ok"        .= True
    , "hash"      .= hash
    , "agent_dir" .= agentDir hash
    ] ++ maybe [] (\n -> ["name" .= n]) mbName

-- | What came of a claim: rejected and shared files come with who has them.
data ClaimResult = ClaimResult
  { claimNew      :: [FilePath]
  , claimShared   :: [(FilePath, Text)]
  , claimRejected :: [(FilePath, Text)]
  }

-- | Claim files (paths relative to the repository's root) for a registered agent.
claimFiles :: Text -> [FilePath] -> Bool -> IO ClaimResult
claimFiles hash paths shared = modifyRegistry $ \reg ->
  case Map.lookup hash reg of
    Nothing -> ioError (userError ("Agent " ++ T.unpack hash ++ " not found in registry"))
    Just info -> do
      let others = Map.delete hash reg
          wanted = [ p | p <- nub (map normalizeSlashes paths)
                       , not (Map.member p (agentClaimed info)) ]
          held = [ (p, agentLabel h reg) | p <- wanted, (h, _) <- take 1 (findClaimers p others) ]
          free = filter (`notElem` map fst held) wanted
          mine = free ++ (if shared then map fst held else [])
          claims = foldr (\p -> Map.insert p (ClaimState False Nothing)) (agentClaimed info) mine
          result = ClaimResult free (if shared then held else []) (if shared then [] else held)
      return (Map.insert hash info { agentClaimed = claims } reg, result)

cmdFilesClaim :: Text -> [FilePath] -> Bool -> IO ()
cmdFilesClaim hash paths shared = do
  result <- claimFiles hash paths shared
  mapM_ (\(p, h) -> printError $ "WARNING: " ++ p ++ " is claimed by " ++ T.unpack h
          ++ ". Message them to coordinate, then use --shared to co-claim.")
        (claimRejected result)
  mapM_ (\(p, h) -> printError $ "INFO: " ++ p ++ " is now co-claimed with " ++ T.unpack h ++ ".")
        (claimShared result)
  let ok = null (claimRejected result)
  printJSON $ encode $ object
    [ "ok"       .= ok
    , "claimed"  .= claimNew result
    , "shared"   .= map fst (claimShared result)
    , "rejected" .= map fst (claimRejected result)
    ]
  if not ok then exitWithCode exitGeneral else return ()

-- | Find which agents have claimed a file
findClaimers :: FilePath -> Map Text AgentInfo -> [(Text, ClaimState)]
findClaimers path agents =
  [ (h, cs)
  | (h, info) <- Map.toList agents
  , (fp, cs) <- Map.toList (agentClaimed info)
  , normalizeSlashes fp == normalizeSlashes path
  ]

-- | Unclaim files
cmdFilesUnclaim :: Text -> [FilePath] -> IO ()
cmdFilesUnclaim hash paths = do
  modifyRegistry $ \reg -> do
    case Map.lookup hash reg of
      Nothing -> return (reg, ())
      Just info -> do
        let newClaimed = foldr (\p m -> Map.delete (normalizeSlashes p) m) (agentClaimed info) paths
        let newInfo = info { agentClaimed = newClaimed }
        return (Map.insert hash newInfo reg, ())

  printJSON $ encode $ object
    [ "ok"        .= True
    , "unclaimed" .= map T.pack paths
    ]

-- | Show file status
cmdFilesStatus :: IO ()
cmdFilesStatus = do
  reg <- readRegistry
  gitResult <- gitStatus
  case gitResult of
    Left err -> do
      jsonError err
      exitWithCode exitGitFailed
    Right files -> do
      let entries = map (buildStatusEntry reg) files
      printJSON $ encode $ object
        [ "ok"    .= True
        , "files" .= entries
        ]

buildStatusEntry :: Registry -> GitFileStatus -> Value
buildStatusEntry reg gfs =
  let path = normalizeSlashes (gfsPath gfs)
      owner = findOwner path reg
  in object
    [ "path"   .= path
    , "status" .= gfsStatus gfs
    , "owner"  .= owner
    ]

findOwner :: FilePath -> Registry -> Text
findOwner path reg =
  case [ h | (h, info) <- Map.toList reg
           , Map.member path (agentClaimed info)
       ] of
    (h:_) -> h
    []    -> "unclaimed"

-- | Commit an agent's claimed files. Files shared with an agent that hasn't
-- committed yet are staged instead, together with the rest of this commit.
cmdCommit :: Text -> Text -> IO ()
cmdCommit hash commitMsg = do
  createDirectoryIfMissing True agentsBaseDir
  withMkdirLock gitLockDir 120.0 $ do
    reg <- readRegistry
    myInfo <- case Map.lookup hash reg of
      Just info -> return info
      Nothing -> do
        jsonError ("Agent " <> hash <> " not found in registry")
        exitWithCode exitGeneral
    dirty <- orGitFailure =<< fmap (fmap (map (normalizeSlashes . gfsPath))) gitStatus

    mapM_ (\p -> printError $ "WARNING: Unclaimed dirty file: " ++ p)
      (filter (\p -> findOwner p reg == "unclaimed") dirty)

    let (stagedClaims, newClaims) = Map.partition claimStaged (agentClaimed myInfo)
        waitingOn fp = [ h | (h, cs) <- findClaimers fp (Map.delete hash reg), not (claimStaged cs) ]
        isDirty = (`elem` dirty)
        new = filter isDirty (Map.keys newClaims)
        -- Staged earlier. Files staged by one commit stay together: they're
        -- ready once none of them waits for anybody.
        waitingMsgs = nub [ claimCommitMsg cs | (fp, cs) <- Map.toList stagedClaims
                                              , isDirty fp, not (null (waitingOn fp)) ]
        (heldClaims, readyClaims) = Map.partition ((`elem` waitingMsgs) . claimCommitMsg)
          (Map.filterWithKey (\fp _ -> isDirty fp) stagedClaims)
        ready = Map.keys readyClaims
        held = Map.keys heldClaims
        blocked = Map.fromList [ (fp, hs) | fp <- new, let hs = waitingOn fp, not (null hs) ]

    if null new && null ready
      then if null held
        then do
          -- Staged claims with nothing left to commit are done with
          releaseClaims reg (Map.keys stagedClaims) [hash]
          printJSON $ encode $ object
            [ "ok"      .= True
            , "message" .= ("No dirty claimed files to commit" :: Text)
            ]
        else do
          let waits = Map.fromList [ (fp, hs) | fp <- held, let hs = waitingOn fp, not (null hs) ]
          printError "WARNING: All claimed files are already staged, waiting on another agent."
          printJSON $ encode $ object
            [ "ok"         .= False
            , "error"      .= ("All claimed files are already staged" :: Text)
            , "waiting_on" .= waits
            ]
          exitWithCode exitGeneral
      else if not (Map.null blocked)
        then stageFiles hash commitMsg new blocked
        else commitFiles hash commitMsg (new ++ ready) dirty reg

orGitFailure :: Either Text a -> IO a
orGitFailure (Right a) = return a
orGitFailure (Left err) = do
  jsonError err
  exitWithCode exitGitFailed

-- | Stage files and leave the commit to the agents they're shared with.
stageFiles :: Text -> Text -> [FilePath] -> Map FilePath [Text] -> IO ()
stageFiles hash commitMsg files blocked = do
  orGitFailure =<< gitAdd files
  let mark fp cs
        | fp `elem` files = cs { claimStaged = True, claimCommitMsg = Just commitMsg }
        | otherwise       = cs
      update info = info { agentClaimed = Map.mapWithKey mark (agentClaimed info) }
  modifyRegistry $ \r -> return (Map.adjust update hash r, ())
  printJSON $ encode $ object
    [ "ok"         .= True
    , "staged"     .= files
    , "waiting_on" .= blocked
    ]

-- | Do the git commit: this agent's files, and what the agents sharing them
-- staged along with them.
commitFiles :: Text -> Text -> [FilePath] -> [FilePath] -> Registry -> IO ()
commitFiles hash commitMsg mine dirty reg = do
  let others = Map.delete hash reg
      partners = Map.filter (any (`Map.member` mineSet) . Map.keys . agentClaimed) others
      mineSet = Map.fromList [ (fp, ()) | fp <- mine ]
      settled fp = all (claimStaged . snd) (findClaimers fp reg)
      theirs = [ fp | info <- Map.elems partners
                    , (fp, cs) <- Map.toList (agentClaimed info)
                    , claimStaged cs, fp `elem` dirty, settled fp ]
      files = nub (mine ++ theirs)
      messages = nub $
        [ (h, m) | fp <- files, (h, cs) <- findClaimers fp reg
                 , claimStaged cs, Just m <- [claimCommitMsg cs] ]
        ++ [(hash, commitMsg)]
  orGitFailure =<< gitAdd files
  result <- gitCommit (T.unpack (combineMessages messages)) files
  case result of
    Left err -> do
      jsonError ("git commit failed: " <> err)
      exitWithCode exitGitFailed
    Right shortHash -> do
      releaseClaims reg files (Map.keys reg)
      postCommit (hash, agentLabel hash reg) shortHash
      printJSON $ encode $ object
        [ "ok"        .= True
        , "commit"    .= shortHash
        , "committed" .= files
        ]

-- | One agent's message stays as it is. Several are marked with who wrote them.
combineMessages :: [(Text, Text)] -> Text
combineMessages msgs
  | length (nub (map fst msgs)) <= 1 = T.intercalate separator (map snd msgs)
  | otherwise = T.intercalate separator [ "[" <> h <> "] " <> m | (h, m) <- msgs ]
  where separator = if any (T.isInfixOf "\n" . snd) msgs then "\n\n" else " | "

-- | Drop these agents' claims on files, as far as they had them in the registry
-- we decided on (a claim made since then stays).
releaseClaims :: Registry -> [FilePath] -> [Text] -> IO ()
releaseClaims before files hashes = modifyRegistry $ \reg -> return (Map.mapWithKey release reg, ())
  where
    release h info
      | h `elem` hashes, Just old <- Map.lookup h before =
          let done = filter (`Map.member` agentClaimed old) files
          in info { agentClaimed = foldr Map.delete (agentClaimed info) done }
      | otherwise = info

-- | List all agents
cmdList :: IO ()
cmdList = do
  reg <- readRegistry
  printJSON $ encode $ object
    [ "ok"     .= True
    , "agents" .= reg
    ]

-- | Unregister an agent: its claims, its reservations and its folder.
removeAgent :: Text -> IO ()
removeAgent hash = do
  mbName <- modifyRegistry $ \reg ->
    return (Map.delete hash reg, agentLabel hash reg <$ Map.lookup hash reg)
  freed <- withMkdirLock reserveLockDir 5.0 $ do
    reservations <- readReservations
    let (theirs, others) = Map.partition ((== hash) . resHolder) reservations
    writeReservations others
    return (Map.keys theirs)
  forgetReader hash
  mapM_ (tellWaiting (hash, fromMaybe hash mbName)) freed
  mapM_ (\name -> postToBoard (hash, name) "leave" "left") mbName
  _ <- try (removeDirectoryRecursive (agentDir hash)) :: IO (Either SomeException ())
  return ()

cmdCleanup :: Text -> IO ()
cmdCleanup hash = do
  removeAgent hash
  printJSON $ encode $ object
    [ "ok"   .= True
    , "hash" .= hash
    ]

-- Reservation helpers

readResources :: IO Resources
readResources = do
  result <- try (retrying (BS.readFile resourcesPath)) :: IO (Either SomeException BS.ByteString)
  case result of
    Left _  -> return Map.empty
    Right bs -> case eitherDecodeStrict' bs of
      Left _  -> return Map.empty
      Right r -> return r

readReservations :: IO Reservations
readReservations = do
  result <- try (retrying (BS.readFile reservationsPath)) :: IO (Either SomeException BS.ByteString)
  case result of
    Left _  -> return Map.empty
    Right bs -> case eitherDecodeStrict' bs of
      Left _  -> return Map.empty
      Right r -> return r

writeReservations :: Reservations -> IO ()
writeReservations res = do
  let tmpPath = reservationsPath <.> "tmp"
  BL.writeFile tmpPath (encode res)
  retrying (renameFile tmpPath reservationsPath)

isExpired :: UTCTime -> Reservation -> Bool
isExpired now r =
  let elapsed = realToFrac (diffUTCTime now (resAcquired r)) :: Double
  in elapsed > fromIntegral (resTtl r)

-- | Reserve a shared resource
cmdReserve :: Text -> Text -> Maybe Int -> Int -> Bool -> IO ()
cmdReserve hash resource mbTtl timeoutSec renew = do
  resources <- readResources
  case Map.lookup resource resources of
    Nothing -> do
      printError $ "WARNING: Unknown resource: " ++ T.unpack resource
      printError $ "Available resources: " ++ show (Map.keys resources)
      jsonError ("Unknown resource: " <> resource)
      exitWithCode exitGeneral
    Just resDef -> do
      let ttl = maybe (resDefaultTtl resDef) id mbTtl
      reserveLoop hash resource ttl timeoutSec renew

-- | Why a resource can't be had: who holds it, and for how many more seconds.
data Busy = Busy Text Int | Stale Text

reserveLoop :: Text -> Text -> Int -> Int -> Bool -> IO ()
reserveLoop hash resource ttl timeoutSec renew = go (timeoutSec * 2)  -- 500ms intervals
  where
    go :: Int -> IO ()
    go remaining = do
      result <- tryReserve hash resource ttl renew
      case result of
        Right () -> stopWaiting hash resource
        -- Expired, but maybe still in use: don't take it, and don't wait for it
        Left (Stale holder) -> do
          waitFor hash resource
          printError $ "BLOCKED: " ++ T.unpack resource ++ " is held by "
            ++ T.unpack holder ++ " (TTL expired). Message them to coordinate:"
            ++ " ask them to release it, or to run your task while they have it."
          printJSON $ encode $ object
            [ "ok"       .= False
            , "error"    .= ("stale_reservation" :: Text)
            , "resource" .= resource
            , "holder"   .= holder
            ]
          exitWithCode exitGeneral
        Left (Busy holder left)
          | remaining <= 0 -> do
              waitFor hash resource
              printError $ "WARNING: Timed out waiting for " ++ T.unpack resource
                ++ " (held by " ++ T.unpack holder
                ++ ", " ++ show left ++ "s remaining)."
              jsonError ("Timed out waiting for " <> resource)
              exitWithCode exitLockTimeout
          | otherwise -> do
              threadDelay 500000  -- 500ms
              go (remaining - 1)

tryReserve :: Text -> Text -> Int -> Bool -> IO (Either Busy ())
tryReserve hash resource ttl renew =
  withMkdirLock reserveLockDir 5.0 $ do
    now <- getCurrentTime
    reg <- readRegistry
    reservations <- readReservations
    let take' refreshed = do
          writeReservations (Map.insert resource (Reservation hash now ttl Nothing) reservations)
          printJSON $ encode $ object $
            [ "ok"       .= True
            , "resource" .= resource
            , "ttl"      .= ttl
            ] ++ [ "refreshed" .= True | refreshed ]
          return (Right ())
    case Map.lookup resource reservations of
      Nothing -> take' False
      Just existing
        | resHolder existing == hash -> take' (not renew)
        -- Nobody left to ask
        | isExpired now existing, not (Map.member (resHolder existing) reg) -> take' False
        | isExpired now existing -> return (Left (Stale (agentLabel (resHolder existing) reg)))
        | otherwise -> do
            let elapsed = realToFrac (diffUTCTime now (resAcquired existing)) :: Double
            return (Left (Busy (agentLabel (resHolder existing) reg) (resTtl existing - round elapsed)))

-- | Release a shared resource
cmdRelease :: Text -> Text -> IO ()
cmdRelease hash resource = do
  released <- withMkdirLock reserveLockDir 5.0 $ do
    reservations <- readReservations
    case Map.lookup resource reservations of
      Nothing -> do
        -- Not reserved, no-op
        printJSON $ encode $ object
          [ "ok"       .= True
          , "resource" .= resource
          ]
        return False
      Just existing
        | resHolder existing == hash -> do
            writeReservations (Map.delete resource reservations)
            printJSON $ encode $ object
              [ "ok"       .= True
              , "resource" .= resource
              ]
            return True
        | otherwise -> do
            printError $ "WARNING: " ++ T.unpack resource ++ " is held by "
              ++ T.unpack (resHolder existing) ++ ", not you."
            jsonError (resource <> " is held by " <> resHolder existing <> ", not you")
            exitWithCode exitGeneral

  when released $ do
    reg <- readRegistry
    tellWaiting (hash, agentLabel hash reg) resource

-- | Show all reservations
cmdReservations :: IO ()
cmdReservations = do
  resources <- readResources
  reservations <- readReservations
  now <- getCurrentTime

  let entries = map (buildResEntry now reservations) (Map.toList resources)
  printJSON $ encode $ object
    [ "ok"        .= True
    , "resources" .= entries
    ]

buildResEntry :: UTCTime -> Reservations -> (Text, ResourceDef) -> Value
buildResEntry now reservations (name, def) =
  case Map.lookup name reservations of
    Nothing -> object
      [ "name"        .= name
      , "description" .= resDescription def
      , "status"      .= ("available" :: Text)
      ]
    Just r
      | isExpired now r -> object
          [ "name"        .= name
          , "description" .= resDescription def
          , "status"      .= ("expired" :: Text)
          , "holder"      .= resHolder r
          ]
      | otherwise ->
          let elapsed = realToFrac (diffUTCTime now (resAcquired r)) :: Double
              remaining = resTtl r - round elapsed
          in object
            [ "name"        .= name
            , "description" .= resDescription def
            , "status"      .= ("reserved" :: Text)
            , "holder"      .= resHolder r
            , "remaining"   .= (remaining :: Int)
            ]

-- | A message for all agents
cmdPost :: Text -> Text -> IO ()
cmdPost hash message
  | T.null (T.strip message) = jsonError "The message is empty" >> exitWithCode exitGeneral
  | otherwise = do
      reg <- readRegistry
      if Map.member hash reg
        then do
          postToBoard (hash, agentLabel hash reg) "message" (T.strip message)
          printJSON $ encode $ object ["ok" .= True]
        else do
          jsonError ("Agent " <> hash <> " not found in registry")
          exitWithCode exitGeneral

-- | The latest posts, as text or as JSON
cmdBoard :: Int -> Bool -> IO ()
cmdBoard count asJson = do
  board <- readBoard
  let posts = filter ((== Nothing) . postTo) (boardPosts board)
      latest = drop (length posts - count) posts
  if asJson
    then printJSON $ encode $ object ["ok" .= True, "posts" .= latest]
    else renderPosts latest >>= mapM_ (BS8.putStrLn . encodeUtf8)

-- | Tee stdin to stdout and output.log
cmdTee :: Text -> IO ()
cmdTee hash = do
  let logPath = outputLog hash
  go logPath
  where
    go logPath = do
      result <- try (BS8.hGetLine stdin) :: IO (Either SomeException BS8.ByteString)
      case result of
        Left _ -> return ()  -- EOF or error
        Right line -> do
          BS8.hPutStrLn stdout line
          hFlush stdout
          BS8.appendFile logPath (line <> "\n")
          go logPath
