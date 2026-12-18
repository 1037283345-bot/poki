import Foundation

/// Offline server-event JSON fixtures transcribed directly from the official Alibaba Cloud
/// Model Studio `Qwen-Audio-ASR-Streaming` WebSocket API reference, plus incompatible
/// `qwen3-asr-flash-realtime` frames used to guard against protocol mixing.
enum BailianStreamingFixtures {
    static func taskStarted(taskID: String, taskUUID: String = "69dc7ec7af9a40118edc548ac3f3d2b4") -> String {
        """
        {
          "header": {
            "task_id": "\(taskID)",
            "task_uuid": "\(taskUUID)",
            "event": "task-started",
            "attributes": {}
          },
          "payload": {}
        }
        """
    }

    static func sentenceBeginEmpty(taskID: String, sentenceID: Int = 1) -> String {
        """
        {
          "header": {
            "task_id": "\(taskID)",
            "event": "result-generated",
            "attributes": {}
          },
          "payload": {
            "output": {
              "sentence": {
                "sentence_id": \(sentenceID),
                "begin_time": 0,
                "end_time": null,
                "text": "",
                "channel_id": 0,
                "sentence_end": false,
                "sentence_begin": true,
                "words": []
              },
              "text": "",
              "request_id": "\(taskID)"
            }
          }
        }
        """
    }

    static func partialResult(
        taskID: String,
        sentenceID: Int = 1,
        text: String,
        outputTextOverride: String? = nil,
        fixedWords: Bool = false
    ) -> String {
        let outputText = outputTextOverride ?? text
        let fixedLiteral = fixedWords ? "true" : "false"
        return """
        {
          "header": {
            "task_id": "\(taskID)",
            "event": "result-generated",
            "attributes": {}
          },
          "payload": {
            "output": {
              "sentence": {
                "sentence_id": \(sentenceID),
                "begin_time": 0,
                "end_time": null,
                "text": "\(escapeJSON(text))",
                "channel_id": 0,
                "sentence_end": false,
                "words": [
                  {
                    "begin_time": 0,
                    "end_time": 320,
                    "text": "\(escapeJSON(text))",
                    "punctuation": "",
                    "fixed": \(fixedLiteral),
                    "speaker_id": null
                  }
                ]
              },
              "text": "\(escapeJSON(outputText))",
              "request_id": "\(taskID)",
              "output": {
                "sentence": {
                  "sentence_id": \(sentenceID),
                  "begin_time": 0,
                  "end_time": null,
                  "text": "\(escapeJSON(text))",
                  "channel_id": 0,
                  "sentence_end": false,
                  "words": []
                },
                "text": "\(escapeJSON(outputText))",
                "request_id": "\(taskID)"
              }
            }
          }
        }
        """
    }

    static func finalResult(
        taskID: String,
        sentenceID: Int = 1,
        text: String,
        outputTextOverride: String? = nil,
        stashText: String = ""
    ) -> String {
        let outputText = outputTextOverride ?? text
        return """
        {
          "header": {
            "task_id": "\(taskID)",
            "event": "result-generated",
            "attributes": {}
          },
          "payload": {
            "output": {
              "sentence": {
                "sentence_id": \(sentenceID),
                "begin_time": 160,
                "end_time": 2480,
                "text": "\(escapeJSON(text))",
                "channel_id": 0,
                "sentence_end": true,
                "words": [
                  {
                    "begin_time": 160,
                    "end_time": 2480,
                    "text": "\(escapeJSON(text))",
                    "punctuation": "",
                    "fixed": true,
                    "speaker_id": null
                  }
                ],
                "stash": {
                  "sentence_id": \(sentenceID + 1),
                  "text": "\(escapeJSON(stashText))",
                  "begin_time": 2480,
                  "current_time": 2600,
                  "words": []
                }
              },
              "text": "\(escapeJSON(outputText))",
              "request_id": "\(taskID)",
              "output": {
                "sentence": {
                  "sentence_id": \(sentenceID),
                  "begin_time": 160,
                  "end_time": 2480,
                  "text": "\(escapeJSON(text))",
                  "channel_id": 0,
                  "sentence_end": true,
                  "words": []
                },
                "text": "\(escapeJSON(outputText))",
                "request_id": "\(taskID)"
              },
              "usage": {
                "duration": 3,
                "input_tokens": 48,
                "output_tokens": 12,
                "total_tokens": 60
              }
            },
            "usage": {
              "duration": 3,
              "input_tokens": 48,
              "output_tokens": 12,
              "total_tokens": 60
            }
          }
        }
        """
    }

    static func heartbeat(taskID: String) -> String {
        """
        {
          "header": {
            "task_id": "\(taskID)",
            "event": "result-generated",
            "attributes": {}
          },
          "payload": {
            "output": {
              "sentence": {
                "sentence_id": 0,
                "begin_time": 0,
                "end_time": null,
                "text": "",
                "channel_id": 0,
                "speaker_id": null,
                "sentence_end": false,
                "heartbeat": true,
                "words": []
              },
              "text": "",
              "request_id": "\(taskID)"
            },
            "usage": {
              "duration": 2
            }
          }
        }
        """
    }

    static func taskFinished(taskID: String) -> String {
        """
        {
          "header": {
            "task_id": "\(taskID)",
            "event": "task-finished",
            "attributes": {}
          },
          "payload": {
            "output": {},
            "usage": {
              "duration": 6,
              "input_tokens": 80,
              "output_tokens": 16,
              "total_tokens": 96
            }
          }
        }
        """
    }

    static func taskFailed(taskID: String, errorCode: String, errorMessage: String) -> String {
        """
        {
          "header": {
            "task_id": "\(taskID)",
            "event": "task-failed",
            "error_code": "\(escapeJSON(errorCode))",
            "error_message": "\(escapeJSON(errorMessage))",
            "attributes": {}
          },
          "payload": {}
        }
        """
    }

    static let incompatibleQwen3RealtimeSessionCreated = """
    {
      "event_id": "event_001",
      "type": "session.created",
      "session": {
        "id": "sess_123",
        "model": "qwen3-asr-flash-realtime"
      }
    }
    """

    static let incompatibleQwen3RealtimeDelta = """
    {
      "event_id": "event_002",
      "type": "conversation.item.input_audio_transcription.delta",
      "item_id": "item_001",
      "delta": "open calculator"
    }
    """

    static let incompatibleQwen3RealtimeCompleted = """
    {
      "event_id": "event_003",
      "type": "conversation.item.input_audio_transcription.completed",
      "item_id": "item_001",
      "transcript": "open calculator"
    }
    """

    private static func escapeJSON(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}
